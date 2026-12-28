%% Shared JSON interface for native hosts. request/1 is transport-independent.
%% macOS main/0 uses app-owned stdin/stdout pipes, never a network listener.
-module(ba_bridge).
-export([main/0, request/1, file_log/0]).

main() ->
    logger:update_handler_config(default, config, #{type => standard_error}),
    file_log(),
    io:setopts(standard_io, [binary, {encoding, utf8}]),
    {ok, _} = beamaudio:start(),
    %% What the window shows arrives as event lines, only when it changes.
    {ok, _} = ba_view_stream:start(fun({event, Body}) -> io:put_chars(standard_io, [Body, $\n]); (heartbeat) -> ok end),
    loop().

%% Each line is answered by its own process (one io request per reply, so
%% lines never interleave); a slow request never holds back the next. The
%% host matches replies by request_id, in any order.
loop() ->
    case io:get_line(standard_io, "") of
        eof -> swarm_sessions:disconnect_all(),init:stop();
        {error, _} -> init:stop(1);
        Line ->
            _ = spawn(fun() -> io:put_chars(standard_io, [request(Line), $\n]) end),
            loop()
    end.

%% Every Device logs to runtime.log in its own state folder, as the CLI does,
%% so problems can be read after the fact (bounded, rotated). Only there: the
%% default console handler goes. On the Mac standard output carries this
%% bridge's JSON; on the iPhone it vanishes with the debugger (turning Wi-Fi
%% off ended a wireless Xcode session, the console write failed with eio, the
%% handler crashed until logger_sup gave up and the whole VM stopped).
%% Elixir's logger application (started for ex_ice) re-adds a console
%% `default` handler unless its `default_handler` is false; that brought the
%% same stop back on 2026-11-29. It also raises the primary level to debug
%% (ICE keepalives every few seconds); keep info. Set before any application starts.
file_log() ->
    case swarm_settings:env("BA_STATE_DIR") of
        false -> ok;
        Dir -> _ = logger:add_handler(state_file,logger_std_h,#{config => #{type => file,
                    file => filename:join(Dir,"runtime.log"),max_no_bytes => 1000000,max_no_files => 3}}),
               _ = logger:remove_handler(default),
               application:set_env(logger,default_handler,false,[{persistent,true}]),
               application:set_env(logger,level,info,[{persistent,true}])
    end.

%% An embedded host can call request/1 without emulating terminal I/O.
%% The single gate for app windows: the page's commands (swarm_device_api's list)
%% and those the native host itself sends (network_changed, view_active).
request(JSON) when is_binary(JSON) ->
    Request=try json:decode(JSON) catch _:_ -> #{} end,
    case Request of
        #{<<"method">> := <<"view_active">>,<<"active">> := Active} when is_boolean(Active) ->
            %% The host app went to the background or came back.
            ok=ba_view_stream:active(Active),
            iolist_to_binary(json:encode(maps:merge(#{<<"error">> => null},maps:with([<<"request_id">>],Request))));
        _ ->
            %% Native host extensions handle private data outside Session dispatch.
            Handlers=application:get_env(ba_device,host_handlers,#{}),
            case maps:find(maps:get(<<"method">>,Request,null),Handlers) of
                {ok,Handler} ->
                    Reply=Handler:request(maps:without([<<"method">>,<<"request_id">>],Request)),
                    iolist_to_binary(json:encode(maps:merge(Reply#{<<"error">> => null},maps:with([<<"request_id">>],Request))));
                error -> dispatch(Request)
            end
    end;
request(JSON) -> request(iolist_to_binary(JSON)).

dispatch(Request) ->
    %% The page's commands and the native host's own; never the CLI's.
    Allowed=lists:member(maps:get(<<"method">>,Request,<<"snapshot">>),swarm_device_api:methods(host)),
    Reply=try case Allowed of
              true -> swarm_sessions:request(Request);
              false -> maps:merge(#{<<"error">> => <<"Unsupported command.">>},maps:with([<<"request_id">>],Request))
          end
          catch _:_ -> maps:merge(#{<<"error">> => <<"Session runtime unavailable.">>},
                                  maps:with([<<"request_id">>],Request)) end,
    iolist_to_binary(json:encode(Reply)).

