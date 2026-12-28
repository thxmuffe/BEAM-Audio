%% Outbound, authenticated WebSocket connection to one Reception, signed with
%% this Device's identity. Owners (swarm_reception of each Session) attach
%% mailboxes and watches by pid; events go to them as {reception,URL,Event}.
-module(swarm_reception_connection).
-behaviour(gen_server).
-export([start_link/1, valid_url/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).
-define(REGISTRATION_CHECK_MS,30000).
start_link(Options) -> gen_server:start_link(?MODULE,{swarm_device_scope:current(),Options},[]).
valid_url(URL) when is_binary(URL), byte_size(URL) =< 512 ->
    try
        #{scheme := Scheme, host := Host} = Map = uri_string:parse(URL),
        true = byte_size(Host) > 0,
        false = maps:is_key(userinfo, Map) orelse maps:is_key(fragment, Map) orelse maps:is_key(query, Map),
        true = Scheme =:= <<"wss">> orelse
               (Scheme =:= <<"ws">> andalso lists:member(Host, [<<"127.0.0.1">>, <<"localhost">>, <<"::1">>])),
        true = lists:member(maps:get(path, Map, <<>>), [<<"/reception">>, <<"/reception">>]),
        true = maps:get(port, Map, 443) > 0 andalso maps:get(port, Map, 443) < 65536,
        true
    catch _:_ -> false end;
valid_url(_) -> false.
init({Device,#{owner := Owner, url := URL}}) ->
    ok=swarm_device_scope:bind(Device),
    true = valid_url(URL),
    {Pub, Private} = swarm_authentication:identity(),
    self() ! connect,
    {ok, #{owner => Owner, identity => binary:encode_hex(Pub), url => URL, private => Private,
           conn => undefined, stream => undefined, ready => false, boxes => #{}, lookups => #{},
           watch => [], online => [], backoff => 500, error => null, resolving => undefined}}.
handle_call(status, _, S) ->
    {reply, #{id => maps:get(identity,S),url => maps:get(url,S),
              connected => maps:get(ready, S), online => maps:get(online, S), watched => maps:get(watch, S), error => maps:get(error, S),diagnostics => swarm_diagnostics:view(S)}, S};
handle_call({lookup,Session,Cap},From,#{ready := true,lookups := Pending}=S) when map_size(Pending)<16 ->
    Request=swarm_hex:random(16),
    case ws(#{op => <<"lookup">>,request => Request,session => Session,mailbox => Cap},S) of
        ok -> erlang:send_after(3000,self(),{lookup_timeout,Request}),
              {noreply,S#{lookups := Pending#{Request => From}}};
        Error -> {reply,Error,S}
    end;
handle_call({lookup,_,_},_,S) -> {reply,{error,disconnected},S}.
%% Owners keep their own view of this connection from these events; a new
%% owner learns the current state when it opens a mailbox.
handle_cast({send, To, Cap, Payload}, #{ready := true} = S) ->
    Frame = #{op => <<"send">>, to => To, mailbox => Cap, payload => Payload,
              request => maps:get(<<"request">>, Payload, null)},
    case ws(Frame, S) of ok -> {noreply, S}; _ -> {noreply, swarm_diagnostics:count(send_dropped, S)} end;
handle_cast({send, _, _, _}, S) -> {noreply, swarm_diagnostics:count(send_dropped, S)};
handle_cast({open,Session,Cap,Owner},S) when is_pid(Owner) ->
    Owners=maps:get(mailbox_owners,S,#{}),
    case lists:member(Owner,maps:values(Owners)) of false -> monitor(process,Owner);true -> ok end,
    case maps:get(ready,S) of
        true -> deliver(Owner,connected,S),deliver(Owner,{presence,maps:get(online,S)},S);
        false -> ok
    end,
    handle_cast({open,Session,Cap},S#{mailbox_owners => Owners#{Cap => Owner}});
handle_cast({watch,Nodes,Owner},S) when is_pid(Owner) ->
    Watches=(maps:get(owner_watches,S,#{}))#{Owner => Nodes},
    handle_cast({watch,lists:usort(lists:append(maps:values(Watches)))},S#{owner_watches => Watches});
handle_cast({detach,Owner},S) ->
    Owners=maps:get(mailbox_owners,S,#{}),Caps=[Cap || {Cap,P} <- maps:to_list(Owners),P=:=Owner],
    Next=lists:foldl(fun(Cap,Acc) -> {noreply,N}=handle_cast({close,Cap},Acc),N end,S,Caps),
    Watches=maps:remove(Owner,maps:get(owner_watches,S,#{})),
    handle_cast({watch,lists:usort(lists:append(maps:values(Watches)))},
        Next#{mailbox_owners => maps:without(Caps,Owners),owner_watches => Watches});
handle_cast({open, Session, Cap}, #{boxes := Boxes} = S) ->
    Next = S#{boxes := Boxes#{Cap => Session}}, maybe_ws(#{op => <<"open">>, session => Session, mailbox => Cap}, Next), {noreply, Next};
handle_cast({close, Cap}, #{boxes := Boxes} = S) ->
    maybe_ws(#{op => <<"close">>, mailbox => Cap}, S), {noreply, S#{boxes := maps:remove(Cap, Boxes)}};
handle_cast({watch, Nodes}, S) ->
    Next = S#{watch := lists:sublist(lists:usort([N || N <- Nodes, is_binary(N)]), 256)},
    maybe_ws(#{op => <<"watch">>, nodes => maps:get(watch, Next)}, Next), {noreply, Next};
%% The network path changed (swarm_reception_sup:network_changed/0). The old
%% connection may be bound to an address that is gone, and would only be
%% noticed dead when TCP gives up: 43 s on the iPhone after Wi-Fi went off
%% (2026-11-29), with every record for Reception waiting behind it. Replace
%% it now, without the backoff; owners hear disconnected, then connected.
handle_cast(network_changed, #{url := URL} = S) ->
    Next = (retry(network_changed, S))#{backoff := 500},
    self() ! connect,
    logger:notice("Reception ~ts: network changed; reconnecting", [URL]),
    {noreply, Next};
handle_cast(_, S) -> {noreply, S}.
%% A platform resolver (iOS getaddrinfo) can take seconds while the network
%% changes; it runs in its own process so this one keeps answering status
%% and send at once (2026-11-29). The first answer or the timeout wins.
handle_info(connect, #{conn := undefined, url := URL} = S) when is_binary(URL) ->
    case swarm_settings:app(reception_resolver) of
        undefined -> {noreply, open(undefined, S)};
        {ok, {Module, Function}} ->
            #{host := Host} = uri_string:parse(URL),
            %% ExICE uses inet lookup. On iOS only names resolved through the
            %% platform resolver are in its host table. Refresh after roaming.
            resolve_ice([H || U <- swarm_settings:app(direct_stun_urls,[]),
                              {ok,#{host := H}} <- ['Elixir.ExSTUN.URI':parse(U)]]),
            Self = self(), Ref = make_ref(),
            _ = swarm_session_scope:spawn(fun() -> Self ! {resolved, Ref, try Module:Function(Host) catch _:_ -> {error, resolver_failed} end} end),
            erlang:send_after(5000, self(), {resolved, Ref, {error, domain_lookup_timeout}}),
            {noreply, S#{resolving := Ref}}
    end;
handle_info({resolved, Ref, Result}, #{conn := undefined, resolving := Ref} = S) ->
    Next = S#{resolving := undefined},
    case Result of
        {ok, Family} -> {noreply, open(Family, Next)};
        _ -> {noreply, retry(connect_failed, Next)}
    end;
handle_info({gun_up, Pid, http}, #{conn := Pid} = S) ->
    Stream = gun:ws_upgrade(Pid, "/reception", [],
        #{max_frame_size => 131072, compress => false}),
    {noreply, S#{stream := Stream}};
handle_info({gun_upgrade, Pid, Stream, [<<"websocket">>], _}, #{conn := Pid, stream := Stream} = S) -> {noreply, S};
handle_info({gun_ws, Pid, Stream, {text, Text}}, #{conn := Pid, stream := Stream} = S) when byte_size(Text) =< 131072 ->
    try {noreply, incoming(json:decode(Text), S)} catch _:_ -> {noreply, retry(invalid_reception_message,S)} end;
handle_info({gun_ws, Pid, Stream, close}, #{conn := Pid, stream := Stream} = S) ->
    {noreply, retry(connection_closed,S)};
handle_info({gun_ws, Pid, Stream, {close,_,_}}, #{conn := Pid, stream := Stream} = S) ->
    {noreply, retry(connection_closed,S)};
handle_info({gun_down, Pid, _, Reason, _}, #{conn := Pid} = S) -> {noreply, retry(Reason,S)};
handle_info({reception_socket_down,_,process,Pid,_},#{conn := Pid}=S) ->
    {noreply,retry(connection_closed,S)};
handle_info({'DOWN',_,process,Owner,_},S) -> handle_cast({detach,Owner},S);
handle_info({handshake_timeout, Pid}, #{conn := Pid, ready := false} = S) -> {noreply, retry(handshake_timeout,S)};
handle_info({gun_error, Pid, _, Reason}, #{conn := Pid} = S) -> {noreply, retry(Reason,S)};
handle_info({gun_error, Pid, Reason}, #{conn := Pid} = S) -> {noreply, retry(Reason,S)};
handle_info({gun_response, Pid, _, _, _, _}, #{conn := Pid} = S) -> {noreply, retry(http_upgrade_rejected,S)};
handle_info({lookup_timeout,Request},S) -> {noreply,lookup_reply(Request,{error,lookup_timeout},S)};
handle_info({timeout,Ref,check_registration},#{registration_check := Ref,presence_pending := true}=S) ->
    {noreply,retry(registration_timeout,S)};
handle_info({timeout,Ref,check_registration},#{registration_check := Ref,ready := true}=S) ->
    {noreply,check_registration(S)};
handle_info(_, S) -> {noreply, S}.
open(Family, #{url := URL} = S) ->
    #{scheme := Scheme, host := Host} = U = uri_string:parse(URL),
    TLS = Scheme =:= <<"wss">>, Port = maps:get(port, U, case TLS of true -> 443; false -> 80 end),
    try
        Opts = #{protocols => [http], retry => 0, connect_timeout => 5000,
                 domain_lookup_timeout => 5000, tls_handshake_timeout => 5000,
                 transport => case TLS of true -> tls; false -> tcp end},
        ResolvedOpts = case Family of undefined -> Opts; _ -> Opts#{tcp_opts => [Family]} end,
        Options = case TLS of true -> ResolvedOpts#{tls_opts => tls_options()}; false -> ResolvedOpts end,
        {ok, Pid} = gun:open(binary_to_list(Host), Port, Options),
        erlang:monitor(process,Pid,[{tag,reception_socket_down}]),
        erlang:send_after(10000, self(), {handshake_timeout, Pid}),
        S#{conn := Pid}
    catch _:_ -> retry(connect_failed,S) end.
incoming(#{<<"op">> := <<"challenge">>, <<"v">> := 1, <<"nonce">> := Nonce}, S)
        when is_binary(Nonce), byte_size(Nonce) =:= 64 ->
    Sig = crypto:sign(eddsa, none, <<"beamaudio-reception/v1:", Nonce/binary>>, [maps:get(private, S), ed25519]),
    ok = ws(#{op => <<"hello">>,v => 1,id => maps:get(identity,S),signature => binary:encode_hex(Sig)},S),S;
incoming(#{<<"op">> := <<"ready">>, <<"v">> := 1, <<"id">> := Id}, S) ->
    Id=maps:get(identity,S),
    Next=check_registration(S#{ready := true,backoff := 500,error := null}),
    [notify(connected,Next) || maps:get(ready,Next)],
    Next;
incoming(#{<<"op">> := <<"delivery">>, <<"from">> := From, <<"mailbox">> := Cap, <<"payload">> := Payload}, #{boxes := Boxes} = S) ->
    Delivery = case {maps:find(Cap, Boxes), Payload} of
        {{ok, Session}, #{<<"session">> := Session}} -> notify({delivery, From, Cap, Payload}, S);
        _ -> ok
    end,
    case Delivery of {error,overloaded} -> swarm_diagnostics:count(reception_owner_overloaded,S);_ -> S end;
%% Time-limited TURN credentials; Reception renews them before they expire.
incoming(#{<<"op">> := <<"turn">>, <<"v">> := 1, <<"servers">> := Servers}, S)
        when is_list(Servers), length(Servers) =< 4 ->
    Relays = [turn_server(T) || T <- Servers],
    resolve_ice([H || #{host := H} <- Relays]),
    ok = swarm_reception_sup:turn(maps:get(url, S), Relays), S;
incoming(#{<<"op">> := <<"presence">>, <<"online">> := Online}, S) when is_list(Online), length(Online) =< 256 ->
    notify({presence, Online}, S), S#{online := Online,presence_pending => false};
incoming(#{<<"op">> := <<"found">>,<<"request">> := Request,<<"owners">> := Owners},S)
        when is_list(Owners),length(Owners)=<16 ->
    true=lists:all(fun(Id) -> swarm_hex:valid(Id,64) end,Owners),
    lookup_reply(Request,{ok,Owners},S);
incoming(#{<<"op">> := <<"error">>, <<"error">> := <<"unauthenticated">>}, S) ->
    retry(registration_lost,S);
incoming(#{<<"op">> := <<"error">>, <<"request">> := Request, <<"error">> := Error}, S) ->
    notify({error, Request, Error}, S), lookup_reply(Request,{error,Error},S#{error := Error});
incoming(_, S) -> S.
%% Resolve once per announcement, outside the WebSocket and ICE workers.
%% Requests already in flight can use the refreshed cache on their next try.
resolve_ice(Hosts) ->
    case swarm_settings:app(reception_resolver) of
        {ok,{M,F}} ->
            [swarm_session_scope:spawn(fun() ->
                case M:F(H) of
                    {ok,_} -> ok;
                    {error,_} -> logger:warning("ICE server DNS lookup failed")
                end
            end) || H <- lists:usort(Hosts)];
        undefined -> ok
    end.

turn_server(#{<<"host">> := H, <<"port">> := P, <<"username">> := U, <<"credential">> := W, <<"expires">> := E})
        when is_binary(H), byte_size(H) =< 253, is_integer(P), P > 0, P < 65536,
             is_binary(U), byte_size(U) =< 256, is_binary(W), byte_size(W) =< 256, is_integer(E) ->
    #{host => H, port => P, username => U, password => W, expires => E}.
lookup_reply(Request,Reply,S) ->
    case maps:take(Request,maps:get(lookups,S,#{})) of
        {From,Rest} -> gen_server:reply(From,Reply),S#{lookups := Rest};
        error -> S
    end.
%% A socket can appear open after Reception loses its registrations. Replay
%% the idempotent mailbox opens, then use the watch reply as a round trip.
check_registration(#{boxes := Boxes,watch := Watch}=S) ->
    Opens=[#{op => <<"open">>,session => Session,mailbox => Cap} || {Cap,Session} <- maps:to_list(Boxes)],
    case lists:all(fun(Message) -> ws(Message,S)=:=ok end,Opens++[#{op => <<"watch">>,nodes => Watch}]) of
        true ->
            Ref=erlang:start_timer(?REGISTRATION_CHECK_MS,self(),check_registration),
            S#{registration_check => Ref,presence_pending => true};
        false -> retry(registration_send_failed,S)
    end.
retry(Reason,S) -> retry(swarm_diagnostics:count(Reason,S)).
retry(#{conn := Pid, backoff := Delay} = S) ->
    [erlang:cancel_timer(Ref) || {ok,Ref} <- [maps:find(registration_check,S)]],
    maps:foreach(fun(_,From) -> gen_server:reply(From,{error,disconnected}) end,maps:get(lookups,S,#{})),
    case Pid of undefined -> ok; _ -> try gun:close(Pid) catch _:_ -> ok end end,
    erlang:send_after(Delay + rand:uniform(250), self(), connect), notify(disconnected, S),
    (maps:without([registration_check,presence_pending],S))#{conn := undefined, stream := undefined, ready := false, online := [],lookups := #{},
       error := <<"Connection failed. Check the reception URL and TLS trust.">>, backoff := min(10000, Delay * 2)}.
maybe_ws(Msg, #{ready := true} = S) -> ws(Msg, S);
maybe_ws(_, _) -> ok.
ws(Msg, #{conn := Pid, stream := Stream}) ->
    Data = iolist_to_binary(json:encode(Msg)),
    case byte_size(Data) =< 131072 of
        true ->
            case process_info(Pid, message_queue_len) of
                {message_queue_len, N} when N < 256 -> gun:ws_send(Pid, Stream, {text, Data});
                _ -> {error, overloaded}
            end;
        false -> {error, too_large}
    end.
%% Mailbox deliveries go to that mailbox's owner; other events to every owner.
notify({delivery,_,Cap,_}=Event,S) ->
    deliver(maps:get(Cap,maps:get(mailbox_owners,S,#{}),maps:get(owner,S)),Event,S);
notify(Event,S) ->
    [deliver(P,Event,S) || P <- lists:usort([maps:get(owner,S)|maps:values(maps:get(mailbox_owners,S,#{}))])],ok.
deliver(P,Event,#{url := URL}) ->
    case process_info(P,message_queue_len) of
        {message_queue_len,N} when N<64 -> P ! {reception,URL,Event},ok;
        _ -> {error,overloaded}
    end.
tls_options() ->
    CA = case swarm_settings:app(reception_cacertfile) of
        {ok, Path} -> [{cacertfile, Path}];
        undefined -> [{cacerts, public_key:cacerts_get()}]
    end,
    [{verify, verify_peer}, {depth, 10},
     {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]} | CA].
terminate(_, #{conn := Pid}) -> case Pid of undefined -> ok; _ -> try gun:close(Pid) catch _:_ -> ok end end, ok.

format_status(Status) ->
    maps:map(fun(state,S) -> maps:with([url,ready,backoff,error],S);
                (log,_) -> []; (_,_) -> redacted end,Status).
