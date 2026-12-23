%% The Reception application: the relay and the web server in front of it.
%% All settings are environment variables (README.md, render.yaml).
-module(ba_reception_service).
-behaviour(application).
-behaviour(supervisor).
-export([start/2, stop/1, init/1]).
-export([turn_credentials/1, version/0]).

start(_, _) ->
    application:set_env(reception, turn, turn(os:getenv("BA_TURN_SECRET"))),
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).
stop(_) -> ok.

%% What runs here. Render names the commit it deployed.
version() ->
    case {application:get_env(reception, build), os:getenv("RENDER_GIT_COMMIT")} of
        {{ok, Build}, _} -> unicode:characters_to_binary(Build);
        {undefined, [_, _, _, _, _, _, _ | _] = Commit} -> iolist_to_binary(["commit ", lists:sublist(Commit, 7)]);
        _ -> <<"unknown">>
    end.

%% rest_for_one: a restarted relay has lost its routes, so every connection
%% closes too; Devices reconnect and announce themselves again.
init([]) ->
    {ok, Ip} = inet:parse_address(os:getenv("BA_RECEPTION_BIND", "127.0.0.1")),
    Port = list_to_integer(os:getenv("PORT", os:getenv("BA_RECEPTION_PORT", "8765"))),
    Dispatch = cowboy_router:compile([{'_', [{"/[...]", ba_reception_socket, []}]}]),
    %% TCP keepalive closes connections to Devices that vanished.
    Listener = ranch:child_spec(reception, ranch_tcp,
        #{socket_opts => [{ip, Ip}, {port, Port}, {send_timeout, 5000}, {send_timeout_close, true}, {keepalive, true}],
          connection_type => supervisor, num_acceptors => 100, max_connections => 16384},
        cowboy_clear, #{connection_type => supervisor, env => #{dispatch => Dispatch}}),
    logger:notice("BEAM Audio Reception ~ts: ws://~s:~b/reception", [version(), inet:ntoa(Ip), Port]),
    {ok, {#{strategy => rest_for_one},
          [#{id => M, start => {M, start_link, []}} || M <- [ba_reception_sessions, ba_reception_cloudflare]] ++ [Listener]}}.

%% TURN relay for Devices whose networks allow no direct path (start.sh runs
%% coturn when the secret is set).
turn(false) -> undefined;
turn(Secret) when length(Secret) >= 32 ->
    Host = os:getenv("BA_TURN_HOST"),
    true = is_list(Host),
    #{secret => list_to_binary(Secret), host => list_to_binary(Host),
      port => list_to_integer(os:getenv("BA_TURN_PORT", "3478")),
      ttl => list_to_integer(os:getenv("BA_TURN_TTL", "86400"))}.

%% Time-limited credentials (coturn's REST scheme, use-auth-secret): the username
%% carries the expiry and Device ID, the password is its HMAC under the shared
%% secret. Devices never get the secret; Reception only signs, coturn relays.
turn_credentials(Id) ->
    case application:get_env(reception, turn, undefined) of
        undefined -> none;
        #{secret := Secret, host := Host, port := Port, ttl := Ttl} ->
            Expires = os:system_time(second) + Ttl,
            User = <<(integer_to_binary(Expires))/binary, ":", Id/binary>>,
            {#{op => turn, v => 1, servers => [#{host => Host, port => Port, username => User, expires => Expires,
                credential => base64:encode(crypto:mac(hmac, sha, Secret, User))}]}, Ttl}
    end.
