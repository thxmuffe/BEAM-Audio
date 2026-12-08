%% Private capabilities and bounded logs use the receiving Device approval pipeline.
%% Only named diagnostic files; never arbitrary paths, identity or settings files.
-module(ba_inspection).
-include_lib("kernel/include/file.hrl").
-export([capabilities/2,read/2,chunk_size/0,validate_request/1,validate_reply/1,error/1,state/1,validate_state/1]).
-define(MAX,8192).
chunk_size() -> ?MAX.
%% Local and remote inspection share one approval decision; public capabilities
%% remain available without Inspect consent.
capabilities(false,_) -> {ok,ba_session_device_handler:capabilities(false)};
capabilities(true,Requester) ->
    case ba_requests:approve(inspect,Requester) of
        ok when Requester=:=<<"local">> -> {ok,ba_session_device_handler:capabilities(true)};
        ok ->
            Caps=ba_session_device_handler:capabilities(true),
            case maps:find(<<"audio">>,Caps) of
                {ok,Rows} -> {ok,Caps#{<<"audio">> := maps:map(fun(_,Row) ->
                    maps:without([<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"meter_stage">>],Row)
                end,Rows)}};
                error -> {ok,Caps}
            end;
        Error -> Error
    end.
%% A bounded, allowlisted view of this Device, not the requester's snapshot.
%% Never include saved invitations, contacts, settings, credentials or workers.
state(Requester) ->
    case ba_requests:approve(inspect,Requester) of
        ok ->
            S=ba_device_state:snapshot(),
            View=#{device => maps:get(device,S),device_name => maps:get(device_name,S),
              observed_at_ms => erlang:system_time(millisecond),
              session => maps:with([state,session,neighbours,participants,neighbour_discovery,neighbour_search],maps:get(session,S,#{})),
              devices => maps:get(devices,S,[]),direct => ba_direct_path:diagnostic_status(),
              excluded => maps:get(excluded,S,[]),clock => maps:get(clock,S,#{}),
              audio => ba_audio_receiver:published_snapshot()},
            Wire=json:decode(iolist_to_binary(json:encode(View))),
            try ok=validate_state(Wire),{ok,Wire} catch error:_ -> {error,unavailable} end;
        Error -> Error
    end.
validate_state(V) ->
    ba_json:exact(V,[<<"device">>,<<"device_name">>,<<"observed_at_ms">>,<<"session">>,<<"devices">>,
                     <<"direct">>,<<"excluded">>,<<"clock">>,<<"audio">>]),
    true=ba_hex:valid(maps:get(<<"device">>,V),64),
    true=is_list(maps:get(<<"devices">>,V)) andalso length(maps:get(<<"devices">>,V))=<128,
    true=lists:all(fun(K) -> is_map(maps:get(K,V)) end,[<<"session">>,<<"direct">>,<<"clock">>,<<"audio">>]),
    true=iolist_size(json:encode(V))=<32768,ok.

validate_request(P) ->
    ba_json:exact(P,[<<"log">>,<<"offset">>,<<"length">>]++
        case maps:is_key(<<"version">>,P) of true -> [<<"version">>];false -> [] end),
    true=lists:member(maps:get(<<"log">>,P),logs()),
    true=uint(maps:get(<<"offset">>,P)),
    N=maps:get(<<"length">>,P),true=is_integer(N) andalso N>0 andalso N=< ?MAX,
    case maps:find(<<"version">>,P) of {ok,V} -> version(V);error -> ok end,ok.
validate_reply(P) ->
    ba_json:exact(P,[<<"data">>,<<"next">>,<<"size">>,<<"version">>,<<"eof">>]),
    B=maps:get(<<"data">>,P),true=is_binary(B) andalso byte_size(B)=<4*((?MAX+2) div 3),
    true=byte_size(base64:decode(B))=< ?MAX,
    true=uint(maps:get(<<"next">>,P)),true=uint(maps:get(<<"size">>,P)),
    version(maps:get(<<"version">>,P)),true=is_boolean(maps:get(<<"eof">>,P)),ok.
version(V) -> true=is_binary(V) andalso byte_size(V)>0 andalso byte_size(V)=<32,ok.
uint(N) -> is_integer(N) andalso N>=0 andalso N=<9007199254740991.
logs() -> [<<"runtime.log">>,<<"runtime.log.0">>,<<"runtime.log.1">>,<<"runtime.log.2">>,
           <<"audio-engine-crash.txt">>].
error(R) -> lists:member(R,[<<"forbidden">>,<<"refused">>,<<"waiting_for_approval">>,<<"declined">>,
                          <<"unavailable">>,<<"log_rotated">>]).
read(P,Requester) ->
    ok=validate_request(P),
    case ba_requests:approve(inspect,Requester) of
        ok -> read_log(P);
        Error -> Error
    end.
read_log(#{<<"log">> := Name}=P) ->
    case ba_settings:env("BA_STATE_DIR") of
        false -> {error,unavailable};
        Dir ->
            case file:open(filename:join(Dir,binary_to_list(Name)),[read,binary,raw]) of
                {ok,F} -> try chunk(F,P) after file:close(F) end;
                _ -> {error,unavailable}
            end
    end.
chunk(F,#{<<"offset">> := Offset,<<"length">> := Length}=P) ->
    case file:read_file_info(F) of
        {ok,#file_info{type=regular,size=Size,inode=Inode}} ->
            Version=integer_to_binary(Inode),
            case maps:get(<<"version">>,P,Version)=:=Version andalso Offset=<Size of
                false -> {error,log_rotated};
                true ->
                    case file:pread(F,Offset,Length) of
                        {ok,Data} -> reply(Data,Offset,Size,Version);
                        eof -> reply(<<>>,Offset,Size,Version);
                        _ -> {error,unavailable}
                    end
            end;
        _ -> {error,unavailable}
    end.
reply(Data,Offset,Size,Version) ->
    Next=Offset+byte_size(Data),
    {ok,#{<<"data">> => base64:encode(Data),<<"next">> => Next,<<"size">> => Size,
          <<"version">> => Version,<<"eof">> => Next>=Size}}.
