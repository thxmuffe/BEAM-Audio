%% TURN credentials from Cloudflare's relay, instead of our own coturn. Off unless
%% BA_TURN_CLOUDFLARE_KEY_ID and BA_TURN_CLOUDFLARE_KEY are set. Traffic over the
%% free part costs money and identities are free to make, so new credentials are
%% limited per network address and in all. A Device without them still connects directly.
-module(ba_reception_cloudflare).
-behaviour(gen_server).
-export([start_link/0, enabled/0, ask/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-define(TTL, 14400).               % seconds; renewed at half
-define(RETRY, 600).               % seconds, after a refusal or an error
-define(PER_ADDRESS, 60).          % new credentials an hour
-define(IN_ALL, 1000).             % new credentials an hour

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
enabled() -> key() =/= none.
%% Read when needed, so that no process state or crash report holds the key.
key() ->
    case [string:trim(os:getenv(V, "")) || V <- ["BA_TURN_CLOUDFLARE_KEY_ID", "BA_TURN_CLOUDFLARE_KEY"]] of
        [[_ | _], [_ | _]] = Key -> list_to_tuple(Key);
        _ -> none
    end.
%% The caller gets {turn, Servers, Seconds}: ask again after Seconds.
ask(Id, Address) -> gen_server:cast(?MODULE, {ask, Id, Address, self()}).

%% issued: a Device that reconnects gets the same credentials, uncounted.
init([]) ->
    {ok, _} = timer:send_interval(3600000, hour),
    {ok, #{issued => #{}, asked => #{}, counts => #{}, in_all => 0}}.
handle_call(_, _, S) -> {reply, {error, invalid}, S}.

handle_cast({ask, Id, Address, Pid}, #{issued := Issued, asked := Asked, counts := Counts, in_all := InAll} = S) ->
    Count = maps:get(Address, Counts, 0),
    Left = case Issued of #{Id := #{expires := Expires}} -> Expires - ?TTL div 2 - now_s(); _ -> 0 end,
    PerAddress = application:get_env(reception, turn_per_address, ?PER_ADDRESS),
    if
        Left > 0 -> Pid ! {turn, [maps:get(Id, Issued)], Left}, {noreply, S};
        Count >= PerAddress; InAll >= ?IN_ALL -> Pid ! {turn, [], ?RETRY}, {noreply, S};
        true ->
            {ok, Ref} = request(key()),
            {noreply, S#{asked := Asked#{Ref => {Id, Pid}}, counts := Counts#{Address => Count + 1}, in_all := InAll + 1}}
    end.

handle_info({http, {Ref, Result}}, #{issued := Issued, asked := Asked} = S) ->
    case maps:take(Ref, Asked) of
        {{Id, Pid}, Rest} ->
            case server(Result) of
                {ok, Server} ->
                    Pid ! {turn, [Server], ?TTL div 2},
                    {noreply, S#{asked := Rest, issued := Issued#{Id => Server}}};
                {error, Reason} ->
                    logger:warning("Cloudflare gave no TURN credentials: ~p", [Reason]),
                    Pid ! {turn, [], ?RETRY}, {noreply, S#{asked := Rest}}
            end;
        error -> {noreply, S}
    end;
handle_info(hour, #{issued := Issued} = S) ->
    Now = now_s(),
    {noreply, S#{counts := #{}, in_all := 0, issued := maps:filter(fun(_, #{expires := E}) -> E > Now end, Issued)}};
handle_info(_, S) -> {noreply, S}.

request({KeyId, Key}) ->
    Base = application:get_env(reception, cloudflare_url, "https://rtc.live.cloudflare.com"),
    httpc:request(post, {Base ++ "/v1/turn/keys/" ++ KeyId ++ "/credentials/generate-ice-servers",
                         [{"authorization", "Bearer " ++ Key}], "application/json", json:encode(#{ttl => ?TTL})},
                  [{timeout, 10000}, {autoredirect, false}, {ssl, httpc:ssl_verify_host_options(true)}],
                  [{sync, false}, {body_format, binary}]).

%% Only what a Device needs: the UDP relay. Never log the body, it holds a password.
server({{_, Status, _}, _, Body}) when Status =:= 200; Status =:= 201 ->
    try
        #{<<"iceServers">> := Servers} = json:decode(Body),
        [#{<<"username">> := User, <<"credential">> := Credential} | _] = [T || #{<<"username">> := _} = T <- Servers],
        {ok, #{host => <<"turn.cloudflare.com">>, port => 3478, username => User, credential => Credential,
               expires => now_s() + ?TTL}}
    catch error:_ -> {error, unexpected_reply} end;
server({{_, Status, _}, _, _}) -> {error, {status, Status}};
server({error, Reason}) -> {error, Reason}.
now_s() -> os:system_time(second).
