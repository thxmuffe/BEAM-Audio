%% Runs inside the BEAM embedded in an iPhone or Android app (ba_beam.c), sharing
%% the actual OTP app and JSON handler.
-module(ba_ios).
-export([main/0, resolve_host/1]).
-ifdef(TEST).
-export([read_line/2]).
-endif.
main() ->
    Root = code:root_dir(),
    code:add_paths(filelib:wildcard(filename:join([Root, "lib", "*", "ebin"]))),
    ok = application:load(ba_device),
    ba_bridge:file_log(),
    %% Neither app ships inet_gethost (iOS cannot spawn it). Resolve through the statically linked
    %% prim_net NIF, then let Gun look up the original hostname in this VM.
    ok = inet_db:set_lookup([file]),
    application:set_env(ba_device, reception_resolver, {?MODULE, resolve_host}),
    application:set_env(ba_device, clock_resolver, {?MODULE, resolve_host}),
    CA = filename:join(code:root_dir(), "cacerts.pem"),
    case filelib:is_file(CA) of true -> application:set_env(ba_device, reception_cacertfile, CA); false -> ok end,
    %% The embedded app is always an unnamed, scoped Session Device.
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = beamaudio:start(),
    Proof = #{status => <<"running">>, otp => list_to_binary(erlang:system_info(otp_release)),
              erts => list_to_binary(erlang:system_info(version)),
              os_pid => list_to_binary(os:getpid()), node => atom_to_binary(node())},
    case swarm_settings:env("BA_PROOF_PATH") of
        false -> ok;
        Path -> ok = file:write_file(Path, json:encode(Proof))
    end,
    {Address, Port} = bridge(),
    {ok, Socket} = gen_tcp:connect(Address, Port,
                                  [binary, {packet, line}, {active, false}], 10000),
    %% What the window shows arrives as event lines, only when it changes.
    {ok, _} = ba_view_stream:start(fun({event, Body}) -> gen_tcp:send(Socket, [Body, $\n]); (heartbeat) -> ok end),
    serve(Socket).

%% All Android apps share 127.0.0.1, so there the host listens on a socket file
%% in its private folder, which no other app can open.
bridge() ->
    case swarm_settings:env("BA_BRIDGE_SOCKET") of
        false -> {{127,0,0,1}, list_to_integer(swarm_settings:env("BA_BRIDGE_PORT"))};
        Path -> {{local, Path}, 0}
    end.

resolve_host(Host) ->
    case net:getaddrinfo(binary_to_list(Host)) of
        {ok, Addresses} ->
            IPv4 = lists:usort([IP || #{family := inet, addr := #{addr := IP}} <- Addresses]),
            IPv6 = lists:usort([IP || #{family := inet6, addr := #{addr := IP}} <- Addresses]),
            case {IPv4, IPv6} of
                {[], []} -> {error, nxdomain};
                _ ->
                    [ok = inet_db:add_host(IP, [binary_to_list(Host)]) || IP <- IPv4 ++ IPv6],
                    {ok, case IPv4 of [] -> inet6; _ -> inet end}
            end;
        Error -> Error
    end.

%% Each request is answered by its own process, so a slow one never holds
%% back the next; the host matches replies by request_id, in any order.
serve(Socket) ->
    case read_line(Socket, []) of
        {ok, Request} ->
            _ = spawn(fun() -> gen_tcp:send(Socket, [ba_bridge:request(Request), $\n]) end),
            serve(Socket);
        {error, _} ->
            %% Do not call init:stop: the VM shares the native app process.
            gen_tcp:close(Socket),
            swarm_sessions:disconnect_all(),
            ok
    end.

%% A line longer than the socket's buffer arrives in pieces.
read_line(Socket, Read) ->
    case gen_tcp:recv(Socket, 0) of
        {ok, Piece} ->
            case binary:last(Piece) of
                $\n -> {ok, [Read, Piece]};
                _ -> read_line(Socket, [Read, Piece])
            end;
        Error -> Error
    end.
