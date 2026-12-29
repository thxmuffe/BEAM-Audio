%% One subscription's media setup on the native engine; control only, never audio.
%%
%% The receiver speaks first: signal.endpoint carries its ephemeral X25519
%% public key and the ICE description of its engine connection. The provider
%% answers with signal.stream: its own ephemeral key, the stream's SRTP key
%% wrapped with the agreed secret (ECDH + HKDF-SHA256, ChaCha20-Poly1305), the
%% stream's SSRC, rate and a recent position, and its own ICE description. Both
%% travel as signed direct records (`listen:` and `stream:`, ba_stream_format)
%% sent only to the other Device; still no key travels in the clear. One
%% stream key per capture lets
%% the provider encrypt each packet once for every receiver.
%%
%% Connectivity is ICE (libjuice in the engine, see ba_stream_ice): both
%% engines gather candidates (local, public via STUN, relayed via TURN), check
%% them and choose the path. When the receiver's network changes it starts a
%% new connection and announces it again (ICE restart); the provider follows,
%% and playback continues from the same buffer. Make before break: the old
%% connection keeps carrying the stream until the new one connects, then it
%% closes (or sooner, if it fails). Two connections exist only for that moment.
%%
%% Received audio belongs to the engine's buffer, not to this attempt. A lost or
%% replaced attempt leaves its speaker playing; the host (media_tail) keeps it
%% until that audio has played out, and the next attempt on the same capture
%% joins the same buffer. A drop (the listener stopped, or the publisher went
%% off air) or a withdrawn permission silences it at once.
-module(ba_media_session).
-behaviour(gen_server).
-export([start_link/1,route_conns/1]).
-export([init/1,handle_continue/2,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
-export([wrap/3,unwrap/3]).

-define(HEARTBEAT,250).
-define(SETUP_TIMEOUT,15000).
-define(NETWORK_CHECK,2000).
%% Listeners one received stream is sent on to, in all Sessions together.
-define(FORWARDS,64).

start_link(Args) -> gen_server:start_link(?MODULE,Args,[]).

init(#{owner := Owner,role := Role,descriptor := D,attempt := Attempt,peer := Peer}=Args) ->
    process_flag(trap_exit,true),
    %% A provider sends what its source captures: system audio or microphone.
    %% A relayed stream is sent by the engine session that receives it, which on
    %% a Bridge belongs to another Session than the listener.
    {Permission,Receiving}=case Role of
        provider ->
            case gen_server:call(maps:get(source_pid,Args),{stream,kind},1000) of
                {ok,Kind} -> {Kind,undefined};
                {ok,Kind,Pid} -> {Kind,Pid}
            end;
        receiver -> {playback,undefined}
    end,
    case ba_audio_policy:enter(Permission) of
        {ok,Token} ->
            Watch=[Owner|[P || P <- [maps:get(source_pid,Args,undefined)],is_pid(P)]],
            [monitor(process,P) || P <- Watch],
            %% ba_audio_sup:start_media started the engine before this worker.
            Engine=case Receiving of undefined -> swarm_session_scope:whereis(ba_audio_engine);_ -> Receiving end,
            monitor(process,Engine),
            {Public,Private}=crypto:generate_key(ecdh,x25519),
            S=#{owner => Owner,role => Role,descriptor => D,attempt => Attempt,peer => Peer,
                permission => Permission,token => Token,engine => Engine,public => Public,private => Private,
                held => maps:get(held,Args,false),
                source => maps:get(source_pid,Args,undefined),open => false,gain => 0.0,path => none,forward_peers => #{}},
            erlang:send_after(?HEARTBEAT,self(),heartbeat),
            erlang:send_after(?SETUP_TIMEOUT,self(),setup_timeout),
            publish_connection(S),
            case Role of
                %% The engine connects after init: its owner never waits on the
                %% engine (2026-11-30: with the network gone a connect took 5 s,
                %% and the receiver and every window waited with it).
                receiver ->
                    case swarm_local_ip:address() of
                        undefined -> erlang:send_after(?NETWORK_CHECK,self(),network_check);
                        _ -> ok
                    end,
                    {ok,S#{interfaces => ba_stream_ice:interfaces()},{continue,connect}};
                provider -> {ok,S}
            end;
        {error,R} -> {stop,R}
    end.

handle_continue(connect,S) -> topology_result(S,{noreply,connect(S)}).

handle_cast(Request,S) -> topology_result(S,on_cast(Request,S)).
handle_info(Message,#{description_request := Request}=S) ->
    Result=case gen_server:check_response(Message,Request) of
        no_reply -> on_info(Message,S);
        Reply -> {noreply,description_result(Reply,maps:remove(description_request,S))}
    end,
    topology_result(S,Result);
handle_info(Message,S) -> topology_result(S,on_info(Message,S)).

topology_result(Old,{noreply,Next}=Result) -> topology_changed(Old,Next),Result;
topology_result(Old,{stop,_,Next}=Result) -> topology_changed(Old,Next),Result.
topology_changed(Old,Next) ->
    Keys=[role,peer,attempt,ssrc,open,path,conn,old_conn,held],
    case maps:with(Keys,Old)=:=maps:with(Keys,Next) of
        true -> ok;
        false -> publish_connection(Next)
    end.

connection_view(S) ->
    Info=maps:with([role,peer,attempt,ssrc,open,path,conn,old_conn],S),
    Info#{connected => media_connected(S),held => maps:get(held,S,false)}.

publish_connection(#{owner := Owner}=S) -> Owner ! {media_connection,self(),connection_view(S)},ok;
publish_connection(_) -> ok.

handle_call(status,_,S) ->
    {reply,#{open => maps:get(open,S),role => maps:get(role,S),connected => media_connected(S),
        setup => #{stage => case maps:get(open,S) of true -> open;false -> engine_negotiating end},
        stats => engine_stats(S)},S};
handle_call({stream,kind},_,#{role := receiver,engine := Engine}=S) -> {reply,{ok,playback,Engine},S};
handle_call({stream,describe},_,#{role := receiver,open := true,engine := Engine,ssrc := Ssrc}=S) ->
    Reply=case ba_audio_engine:command(Engine,#{op => receiver_index,ssrc => Ssrc}) of
        {ok,#{packet_index := Index,position := Position}} ->
            {ok,#{ssrc => Ssrc,key => maps:get(key,S),rate => maps:get(rate,S),packet_index => Index,position => Position}};
        _ -> {error,capture_starting}
    end,
    {reply,Reply,S};
handle_call({stream,describe},_,#{role := receiver}=S) -> {reply,{error,capture_starting},S};
%% From this Session's stream host, or on a Bridge from another Session's.
handle_call({attach,Pid},_,#{role := receiver,open := true,forward_peers := Peers}=S)
        when is_pid(Pid),node(Pid)=:=node(),map_size(Peers)<?FORWARDS ->
    monitor(process,Pid),{reply,ok,S#{forward_peers := Peers#{Pid => []}}};
handle_call({stream,{add_peers,Pid,Routes}},{Pid,_},#{role := receiver,forward_peers := Peers}=S)
        when is_map_key(Pid,Peers),is_list(Routes),length(Routes)=<1 ->
    Next=S#{forward_peers := Peers#{Pid := Routes}},
    case forward_routes(Next) of
        ok -> {reply,ok,Next};
        Error -> {reply,Error,S}
    end;
handle_call({revoke_permissions,_},_,S) -> {stop,normal,ok,S#{drop => true}};
handle_call(_,_,S) -> {reply,{error,unsupported_engine_command},S}.

%% Play or pause this stream's output; sent, not awaited (the engine may be slow).
on_cast({output,Action},#{role := receiver}=S) when Action=:=play;Action=:=pause ->
    Gain=case Action of play -> 1.0;pause -> 0.0 end,
    case maps:find(ssrc,S) of
        {ok,Ssrc} -> _=command(S,#{op => volume,ssrc => Ssrc,gain => Gain});
        error -> ok
    end,
    {noreply,S#{gain := Gain}};
on_cast({flow,Held},#{role := provider}=S) when is_boolean(Held) ->
    case maps:get(held,S,false)=:=Held of
        true -> {noreply,S};
        false -> Next=S#{held => Held},send_routes(Next),{noreply,Next}
    end;
%% The provider decides locally how to respond to the listener's observation.
on_cast({observation,duplicate},#{role := provider}=S) -> on_cast({flow,true},S);
on_cast({observation,needed},#{role := provider}=S) -> on_cast({flow,false},S);
%% The receiver's connection (first, or new after a network change): answer
%% with a fresh connection of our own; the stream goes there once ICE connects.
%% More candidates with the same credentials update the existing connection.
on_cast({signal,#{<<"kind">> := <<"signal.endpoint">>,<<"ice">> := Remote}=P},#{role := provider,conn := Conn}=S) ->
    case command(S,#{op => remote,conn => Conn,description => Remote}) of
        {ok,_} ->
            Next=S#{endpoint => P},
            {noreply,case maps:find(ice_local,Next) of
                {ok,Description} -> describe(Description,Next);
                error -> Next
            end};
        _ -> {noreply,remote(connect(S#{endpoint => P}))}
    end;
on_cast({signal,#{<<"kind">> := <<"signal.endpoint">>}=P},#{role := provider}=S) ->
    {noreply,remote(connect(S#{endpoint => P}))};
on_cast({signal,#{<<"kind">> := <<"signal.stream">>,<<"ice">> := Remote}=P},#{role := receiver,conn := Conn,engine := Engine}=S) ->
    case ba_audio_engine:command(Engine,#{op => remote,conn => Conn,description => Remote}) of
        {ok,_} ->
            case maps:get(open,S) orelse maps:is_key(ssrc,S) of
                true -> {noreply,S};  % a new provider connection for a stream already playing
                false ->
                    #{<<"public">> := Peer,<<"wrapped">> := Wrapped,<<"ssrc">> := Ssrc,<<"rate">> := Rate,<<"position">> := Position,<<"packet_index">> := Index}=P,
                    Key=unwrap(binary:decode_hex(Wrapped),secret(binary:decode_hex(Peer),S),maps:get(attempt,S)),
                    {noreply,start_speaker(S#{ssrc => Ssrc,key => Key,rate => Rate,position => Position,packet_index => Index})}
            end;
        %% The answer to a connection this one already replaced (the network
        %% changed twice in a row): the provider answers the newer one as well.
        {error,Reason} ->
            logger:notice("Audio route: ignored an answer for a replaced connection (~ts)",[Reason]),
            {noreply,S}
    end;
on_cast(close,S) -> {stop,normal,S};
on_cast(drop,S) -> {stop,normal,S#{drop => true}};
on_cast(_,S) -> {noreply,S}.

on_info(heartbeat,S) ->
    case live(S) of
        false -> {stop,permission_revoked,S};
        true ->
            erlang:send_after(?HEARTBEAT,self(),heartbeat),
            {noreply,check_fresh(follow_delay(S))}
    end;
%% Our side of the connection is ready: send its description to the peer.
on_info({ba_audio_engine,_,#{event := <<"ice_description">>,conn := Conn,description := Description}},#{conn := Conn}=S) ->
    {noreply,describe(Description,S)};
%% A failed ICE agent cannot carry this attempt. End it so the receiver's
%% retained subscription can retry; keeping a dead provider here would reject
%% that retry because it carries a fresh attempt ID.
on_info({ba_audio_engine,_,#{event := <<"ice_state">>,conn := Conn,state := <<"failed">>}},#{conn := Conn}=S) ->
    logger:notice("Audio route: ICE failed; closing media attempt"),
    relay_needed(S),
    {stop,{shutdown,ice_failed},count(ice_failures,S#{path := failed})};
on_info({ba_audio_engine,_,#{event := <<"ice_state">>,conn := Conn,state := State}=E},#{conn := Conn}=S) ->
    {noreply,ice_state(State,E,S)};
%% The connection being replaced failed before its successor connected.
on_info({ba_audio_engine,_,#{event := <<"ice_state">>,conn := Old,state := <<"failed">>}},#{old_conn := Old}=S) ->
    case S of #{role := receiver,owner := Owner} -> Owner ! {media_input_closed,self()};_ -> ok end,
    {noreply,retire(S)};
on_info(network_check,#{role := receiver}=S) ->
    erlang:send_after(?NETWORK_CHECK,self(),network_check),
    {noreply,check_network(S)};
%% The OS reported a path change (iPhone): check now, not at the next poll.
on_info(network_hint,#{role := receiver}=S) -> {noreply,check_network(S)};
on_info(retry_connect,#{conn := _}=S) -> {noreply,S};
on_info(retry_connect,S) -> {noreply,remote(connect(S))};
on_info(retry_speaker,#{open := false}=S) -> {noreply,start_speaker(S)};
on_info(retry_provide,#{role := provider,ice_local := Description}=S) -> {noreply,describe(Description,S)};
on_info(setup_timeout,#{open := false}=S) -> relay_needed(S),{stop,engine_setup_timeout,S};
on_info({'DOWN',_,process,Pid,_},#{role := receiver,forward_peers := Peers}=S) when is_map_key(Pid,Peers) ->
    Next=S#{forward_peers := maps:remove(Pid,Peers)},
    _=forward_routes(Next),{noreply,Next};
on_info({'DOWN',_,process,Engine,_},#{engine := Engine}=S) -> {stop,audio_engine_down,maps:without([ssrc,conn,old_conn],S)};
%% The owner (receiver or capture) stopped: an orderly stop, debug only.
on_info({'DOWN',_,process,_,_},S) -> logger:debug("Audio route stops with its owner"),{stop,{shutdown,owner_down},S};
on_info(Message,#{speaker_request := {Request,Delay}}=S) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> {noreply,S};
        Result -> {noreply,speaker_result(Result,Delay,maps:remove(speaker_request,S))}
    end;
on_info(_,S) -> {noreply,S}.

terminate(Reason,#{engine := Engine}=S) ->
    case S of #{role := receiver,owner := Owner} -> Owner ! {media_input_closed,self()};_ -> ok end,
    %% Before waiting for transport teardown: the listener's stop is immediate.
    case S of
        #{role := receiver,ssrc := Ssrc,open := Open} when Open;is_map_key(speaker_request,S) ->
            end_speaker(Reason,Ssrc,S);
        _ -> ok
    end,
    [try ba_audio_engine:command(Engine,#{op => disconnect,conn => C},1000) catch exit:_ -> ok end || K <- [conn,old_conn],{ok,C} <- [maps:find(K,S)]],
    ok;
terminate(_,_) -> ok.

%% Stop now, or hand the speaker to the host to play out what it has.
end_speaker(Reason,Ssrc,#{engine := Engine,attempt := Attempt}=S)
        when Reason=:=permission_revoked;Reason=:={shutdown,owner_down};map_get(drop,S) ->
    ba_speaker:stop(Engine,Ssrc,Attempt);
end_speaker(_,Ssrc,#{attempt := Attempt,owner := Owner}) -> Owner ! {media_tail,Ssrc,Attempt},ok.

format_status(Status) ->
    maps:map(fun(state,S) -> maps:with([role,open,ssrc,path],S);(log,_) -> [];(_,_) -> redacted end,Status).

%% A failed or timed-out attempt: the next one to this Peer may use TURN relays.
relay_needed(#{peer := Peer}) -> swarm_reception_sup:relay_needed(Peer);
relay_needed(_) -> ok.

%% ---- Connections ------------------------------------------------------------------
%% New addresses mean a new network: a new ICE connection (ICE restart).
check_network(S) ->
    Now=ba_stream_ice:interfaces(),
    case Now=:=maps:get(interfaces,S) of
        true -> S;
        false ->
            logger:notice("Audio route: network changed; reconnecting"),
            ba_response_time:network_changed(),
            %% Playing audio cannot wait for a direct try to fail first.
            relay_needed(S),
            connect(S#{interfaces := Now,reconnecting => true})
    end.

%% A new ICE connection replaces the previous one (first setup or ICE restart).
%% The previous one stays open until the new one connects (make before break);
%% one still waiting from an earlier change is closed now. An engine that does
%% not answer (the network just went) is asked again in a second; the setup
%% timeout ends an attempt that never connects.
connect(S0) ->
    S=case maps:take(conn,S0) of {Old,S1} -> (retire(S1))#{old_conn => Old};error -> S0 end,
    Conn=erlang:unique_integer([positive]) band 16#7fffffff,
    case command(S,(ba_stream_ice:ice_config(maps:get(peer,S)))#{op => connect,conn => Conn}) of
        {ok,_} -> (maps:remove(ice_local,S))#{conn => Conn,path => none};
        _ ->
            logger:notice("Audio route: the engine did not open a connection; trying again"),
            erlang:send_after(1000,self(),retry_connect),(maps:remove(ice_local,S))#{path => none}
    end.
%% The provider hands the listener's description to its connection, once it has one.
remote(#{role := provider,conn := Conn,endpoint := #{<<"ice">> := Remote}}=S) ->
    _=command(S,#{op => remote,conn => Conn,description => Remote}),S;
remote(S) -> S.
%% Close the connection the current one replaced.
retire(#{old_conn := Old}=S) -> _=command(S,#{op => disconnect,conn => Old}),maps:remove(old_conn,S);
retire(S) -> S.
command(#{engine := Engine},Command) ->
    try ba_audio_engine:command(Engine,Command) catch exit:_ -> {error,engine_timeout} end.

describe(Description,#{role := receiver,owner := Owner,public := Public}=S) ->
    Owner ! {media_signal,self(),#{<<"kind">> => <<"signal.endpoint">>,<<"public">> => binary:encode_hex(Public),
        <<"ice">> => Description}},
    S#{ice_local => Description};
describe(Description,#{role := provider,source := Source}=S) ->
    Next=S#{ice_local => Description},
    case maps:is_key(description_request,Next) of
        true -> Next;
        false -> Next#{description_request => gen_server:send_request(Source,{stream,describe})}
    end.

description_result({reply,{ok,#{ssrc := Ssrc,key := StreamKey,rate := Rate,packet_index := Index,position := Position}}},
                   #{attempt := Attempt,endpoint := #{<<"public">> := Peer},ice_local := Description}=S) ->
            Wrapped=wrap(StreamKey,secret(binary:decode_hex(Peer),S),Attempt),
            Message=#{<<"kind">> => <<"signal.stream">>,
                <<"public">> => binary:encode_hex(maps:get(public,S)),<<"wrapped">> => binary:encode_hex(Wrapped),
                <<"ssrc">> => Ssrc,<<"rate">> => Rate,<<"position">> => Position,<<"packet_index">> => Index,<<"ice">> => Description},
            maps:get(owner,S) ! {media_signal,self(),Message},
            S#{open := true,ssrc => Ssrc};
description_result(_,S) ->
    erlang:send_after(100,self(),retry_provide),S.

%% ICE reports progress; once connected, the stream goes on this connection.
%% The path is the selected candidate pair: host (same network), srflx or prflx
%% (through NATs), relay (through TURN).
ice_state(State,E,#{peer := Peer}=S) when State=:= <<"connected">>;State=:= <<"completed">> ->
    Path=path(maps:get(local,E,<<"unknown">>),maps:get(remote,E,<<"unknown">>)),
    case maps:get(path,S) of
        Path -> S;
        _ ->
            logger:notice("Audio route: ICE ~ts via ~ts (~ts)",[State,Path,maps:get(remote_address,E,<<"?">>)]),
            swarm_session:media_connected(Peer),
            send_routes(S#{path := Path}),
            %% Timings settle again from the moment audio returns.
            case maps:take(reconnecting,S) of
                {true,_} -> ba_response_time:network_changed();
                error -> ok
            end,
            %% The stream now runs here: the replaced connection can go.
            input_ready(count(route_changes,retire(maps:remove(reconnecting,S#{path := Path}))))
    end;
ice_state(_,_,S) -> S.
input_ready(#{role := receiver,open := true,ssrc := Ssrc,conn := Conn,path := Path,owner := Owner,peer := Peer}=S)
        when Path=/=none,Path=/=failed ->
    Owner ! {media_input,self(),Ssrc,Conn,Peer},S;
input_ready(S) -> S.
send_routes(#{role := provider,source := Source}=S) ->
    Routes=case S of
        %% A held input still answers the listener's bounded history requests.
        #{held := true,conn := Conn,path := Path} when Path=/=none,Path=/=failed -> [{standby,Conn}];
        #{held := true} -> [];
        #{conn := Conn,path := Path} when Path=/=none,Path=/=failed -> [Conn];
        #{old_conn := Old} -> [Old];
        _ -> []
    end,
    %% A source that has just stopped is no fault: its 'DOWN' ends this worker.
    try ok=gen_server:call(Source,{stream,{add_peers,self(),Routes}},1000)
    catch exit:{Reason,_} when Reason=:=normal;Reason=:=noproc;Reason=:=shutdown;element(1,Reason)=:=shutdown -> ok end;
send_routes(_) -> ok.
forward_routes(#{engine := Engine,ssrc := Ssrc,attempt := Attempt,forward_peers := Peers}) ->
    case ba_audio_engine:command(Engine,(route_conns(Peers))#{op => forward_route,ssrc => Ssrc,owner => Attempt}) of
        {ok,_} -> ok;
        Error -> Error
    end.
%% The connections a stream is sent on, and the held ones that only get resends.
route_conns(Peers) ->
    All=lists:append(maps:values(Peers)),
    #{conns => [C || C <- All,not is_tuple(C)],standby => [C || {standby,C} <- All]}.
media_connected(#{path := Path}=S) ->
    (Path=/=none andalso Path=/=failed) orelse is_map_key(old_conn,S).
path(<<"relay">>,_) -> relay;
path(_,<<"relay">>) -> relay;
path(<<"host">>,<<"host">>) -> direct;
path(_,_) -> nat.
count(K,S) -> S#{K => maps:get(K,S,0)+1}.

%% ---- Receiver ---------------------------------------------------------------------
start_speaker(#{speaker_request := _}=S) -> S;
start_speaker(#{engine := Engine,attempt := Attempt}=S) ->
    case ba_speaker:start(Engine,(maps:with([ssrc,rate,position,key,gain,packet_index],S))#{owner => Attempt}) of
        waiting -> erlang:send_after(?HEARTBEAT,self(),retry_speaker),S;
        %% Still accept close and timeout messages for this attempt while it
        %% starts. Readiness counts from the first attempt, retries included.
        Pending -> S#{speaker_request => Pending,
                      speaker_started_at => maps:get(speaker_started_at,S,erlang:monotonic_time(millisecond))}
    end.

speaker_result({reply,{ok,_}},Delay,#{owner := Owner,speaker_started_at := Started}=S) ->
    Owner ! {media_measurement,speaker_start_ms,erlang:monotonic_time(millisecond)-Started},
    Owner ! {media_transport,self(),open},input_ready(S#{open := true,delay => Delay});
speaker_result({reply,{error,<<"clock mapping required",_/binary>>}},_,S) ->
    erlang:send_after(?HEARTBEAT,self(),retry_speaker),S;
speaker_result({reply,{error,Reason}},_,S) ->
    case maps:get(speaker_error,S,undefined) of
        Reason -> ok;
        _ -> logger:notice("Audio output not started: ~ts; trying again",[Reason])
    end,
    erlang:send_after(1000,self(),retry_speaker),S#{speaker_error => Reason};
speaker_result(_,_,S) -> S.

%% The Response time can change while playing (ba_speaker:follow/3).
follow_delay(#{role := receiver,open := true,delay := Old,engine := Engine,ssrc := Ssrc}=S) ->
    case ba_speaker:follow(Engine,Ssrc,Old) of
        {New,{ok,_}} -> S#{delay := New};
        unchanged -> S
    end;
follow_delay(S) -> S.

%% Confirm fresh authenticated packets are arriving before this receiver offers to forward.
check_fresh(#{role := receiver,open := true,engine := Engine,ssrc := Ssrc,owner := Owner}=S) ->
    Now=erlang:monotonic_time(millisecond),
    case Now-maps:get(fresh_checked_at,S,Now-500)>=500 of
        false -> S;
        true ->
            %% A late packet is still forwardable. Use the same native
            %% freshness test as receiver_index, without draining status
            %% or polling all other streams for every upstream worker.
            case try ba_audio_engine:command(Engine,#{op => receiver_fresh,ssrc => Ssrc},500)
                 catch exit:_ -> error end of
                {ok,#{fresh := Fresh}} ->
                    case maps:get(fresh,S,false)=:=Fresh of
                        true -> ok;
                        false -> Owner ! {media_fresh,self(),Fresh}
                    end,
                    S#{fresh => Fresh,fresh_checked_at => Now};
                _ -> S#{fresh_checked_at => Now}
            end
    end;
check_fresh(S) -> S.

%% ---- Keys -----------------------------------------------------------------------------
secret(PeerPublic,#{private := Private}) when byte_size(PeerPublic)=:=32 ->
    crypto:compute_key(ecdh,PeerPublic,Private,x25519).
%% HKDF-SHA256 (RFC 5869) from the X25519 secret, bound to this attempt.
kek(Secret,Attempt) ->
    Prk=crypto:mac(hmac,sha256,Attempt,Secret),
    crypto:mac(hmac,sha256,Prk,<<"ba engine stream key v1",1>>).
%% Each ephemeral key pair serves one attempt, so a zero nonce is never reused.
wrap(StreamKey,Secret,Attempt) ->
    {Cipher,Tag}=crypto:crypto_one_time_aead(chacha20_poly1305,kek(Secret,Attempt),<<0:96>>,StreamKey,Attempt,true),
    <<Cipher/binary,Tag/binary>>.
unwrap(<<Cipher:30/binary,Tag:16/binary>>,Secret,Attempt) ->
    case crypto:crypto_one_time_aead(chacha20_poly1305,kek(Secret,Attempt),<<0:96>>,Cipher,Attempt,Tag,false) of
        error -> error(stream_key_unwrap_failed);
        Key -> Key
    end.

%% ---- Helpers --------------------------------------------------------------------------
live(S) -> ba_audio_policy:valid(maps:get(permission,S),maps:get(token,S)).
%% The engine's own counters for this stream, as bounded integers for
%% diagnostics, with the path ICE chose. The scheduling error covers the time
%% since the previous read.
engine_stats(#{role := Role,open := true,engine := Engine}=S) ->
    try ba_audio_engine:command(Engine,#{op => status},500) of
        {ok,Status} -> maps:merge(stream_stats(Role,Status,S),path_stats(S));
        _ -> #{}
    catch exit:_ -> #{} end;
engine_stats(_) -> #{}.
path_stats(S) ->
    Path=maps:get(path,S),
    #{path_direct => flag(Path=:=direct),path_nat => flag(Path=:=nat),path_relay => flag(Path=:=relay),
      path_none => flag(Path=:=none orelse Path=:=failed),
      route_changes => maps:get(route_changes,S,0),ice_failures => maps:get(ice_failures,S,0)}.
flag(true) -> 1;
flag(false) -> 0.
stream_stats(receiver,#{speakers := Speakers},#{ssrc := Ssrc}) ->
    case [X || #{ssrc := I}=X <- Speakers,I=:=Ssrc] of
        [#{error := E}=X] -> (maps:with([packets,duplicates,late,early,rejected,missing_frames,jumps,nacks,recovered],X))#{
            schedule_error_max_us => round(maps:get(max_us,E)),schedule_error_mean_us => round(maps:get(mean_us,E)),
            timing => maps:get(timing,X,#{})};
        [] -> #{}
    end;
stream_stats(provider,#{captures := Captures},#{ssrc := Ssrc}) ->
    case [C || #{ssrc := I}=C <- Captures,I=:=Ssrc] of
        [#{error := E}=C] ->
            #{capture => Ssrc,sent => maps:get(sent,C),send_errors => maps:get(send_errors,C),capture_overruns => maps:get(overruns,C),
              capture_jumps => maps:get(jumps,C),capture_error_max_us => round(maps:get(max_us,E)),retransmits => maps:get(retransmits,C)};
        [] -> #{}
    end;
stream_stats(_,_,_) -> #{}.
