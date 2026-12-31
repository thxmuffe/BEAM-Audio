%% Private capabilities and bounded logs use the receiving Device approval pipeline.
%% Only named diagnostic files; never arbitrary paths, identity or settings files.
-module(ba_inspection).
-include_lib("kernel/include/file.hrl").
-behaviour(swarm_reads).
-export([validate_request/1,error/1,validate_state/1]).
-export([valid_read/1,read_lane/1,handle_read/3,answer_read/2,check_reply/2,valid_public_capabilities/1]).
%% Another Device sees meters only in collected graph reports.
capabilities(<<"local">>) -> ba_session_device_handler:capabilities(true);
capabilities(_) ->
    Caps=ba_session_device_handler:capabilities(true),
    case maps:find(<<"audio">>,Caps) of
        {ok,Rows} -> Caps#{<<"audio">> := maps:map(fun(_,Row) ->
            maps:without(ba_meter:signal_fields(),Row)
        end,Rows)};
        error -> Caps
    end.
%% A bounded, allowlisted view of this Device, not the requester's snapshot.
%% Never include saved invitations, contacts, settings, credentials or workers.
state() ->
    S=ba_device_state:snapshot(),
    View=(swarm_inspection:network_state(S))#{devices => maps:get(devices,S,[]),clock => maps:get(clock,S,#{}),
      audio => ba_stream_host:published_snapshot()},
    Wire=json:decode(iolist_to_binary(json:encode(View))),
    try ok=validate_state(Wire),{ok,Wire} catch error:_ -> {error,unavailable} end.
validate_state(V) ->
    swarm_json:exact(V,[<<"device">>,<<"device_name">>,<<"observed_at_ms">>,<<"session">>,<<"devices">>,
                     <<"direct">>,<<"excluded">>,<<"clock">>,<<"audio">>]),
    true=swarm_hex:valid(maps:get(<<"device">>,V),64),
    true=is_list(maps:get(<<"devices">>,V)) andalso length(maps:get(<<"devices">>,V))=<128,
    true=lists:all(fun(K) -> is_map(maps:get(K,V)) end,[<<"session">>,<<"direct">>,<<"clock">>,<<"audio">>]),
    true=iolist_size(json:encode(V))=<32768,ok.

validate_request(P) ->
    swarm_json:exact(P,[<<"log">>,<<"offset">>,<<"length">>]++
        case maps:is_key(<<"version">>,P) of true -> [<<"version">>];false -> [] end),
    true=lists:member(maps:get(<<"log">>,P),logs()),
    true=swarm_json:count(maps:get(<<"offset">>,P)),
    N=maps:get(<<"length">>,P),true=is_integer(N) andalso N>0 andalso N=< swarm_inspection:chunk_size(),
    case maps:find(<<"version">>,P) of {ok,V} -> swarm_inspection:version(V);error -> ok end,ok.
logs() -> [<<"runtime.log">>,<<"runtime.log.0">>,<<"runtime.log.1">>,<<"runtime.log.2">>,
           <<"audio-engine-crash.txt">>].
error(R) -> lists:member(R,[<<"forbidden">>,<<"refused">>,<<"waiting_for_approval">>,<<"declined">>,
                          <<"unavailable">>,<<"log_rotated">>]).
read_log(#{<<"log">> := Name}=P) ->
    case swarm_settings:env("BA_STATE_DIR") of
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

%% The one consent check of every read. Public capabilities need none, and log
%% files always the full Inspect gate; Strict permits the other diagnostics.
access(#{<<"read">> := <<"capabilities">>,<<"metrics">> := false},_) -> ok;
access(#{<<"read">> := <<"inspect">>},Requester) -> swarm_requests:approve(inspect,Requester);
access(_,Requester) ->
    case swarm_device_config:snapshot() of
        #{preset := strict} -> ok;
        _ -> swarm_requests:approve(inspect,Requester)
    end.

%% ---- Reads of this Device by another (swarm_reads carries them) ----
valid_read(#{<<"read">> := <<"joins">>}=Read) -> swarm_inspection:valid_joins(Read);
valid_read(#{<<"read">> := <<"help">>}=R) -> swarm_report_helpers:valid(maps:remove(<<"read">>,R));
valid_read(#{<<"read">> := <<"streams">>,<<"before">> := B}=R) when map_size(R)=:=2 ->
    true=swarm_json:count(B) andalso B>0,ok;
valid_read(#{<<"read">> := Type,<<"from_ms">> := F,<<"to_ms">> := T}=R) when map_size(R)=:=3,(Type=:=<<"levels">> orelse Type=:=<<"summary">>) ->
    true=swarm_json:count(F) andalso swarm_json:count(T) andalso F=<T,ok;
valid_read(#{<<"read">> := Type}=R) when map_size(R)=:=1,(Type=:=<<"state">> orelse Type=:=<<"endpoints">>) -> ok;
valid_read(#{<<"read">> := <<"capabilities">>,<<"metrics">> := M}=R) when is_boolean(M),map_size(R)=:=2 -> ok;
valid_read(#{<<"read">> := <<"inspect">>}=R) -> validate_request(maps:remove(<<"read">>,R)).

%% Measured histories are read on the Graph lane; what the Device itself is,
%% its state, capabilities and logs, on its own.
read_lane(#{<<"read">> := Type}) when Type=:= <<"joins">>;Type=:= <<"streams">>;Type=:= <<"levels">>;Type=:= <<"summary">>;Type=:= <<"endpoints">>;Type=:= <<"help">> -> swarm_graph_lane;
read_lane(_) -> swarm_gossip.

%% The verified requester determines consent. Swarm owns the return path.
-spec handle_read(map(),binary(),swarm:request()) -> ok.
handle_read(Read,Peer,Request) ->
    swarm:reply(Request,answer_read(Read,Peer)).

answer_read(Read,Peer) ->
    ok=valid_read(Read),
    case access(Read,Peer) of
        ok -> value(Read,Peer);
        Error -> Error
    end.

value(#{<<"read">> := <<"streams">>,<<"before">> := Before},_) -> ba_stream_history:page(Before);
value(#{<<"read">> := <<"joins">>}=Read,Peer) -> swarm_inspection:joins(Read,Peer);
value(#{<<"read">> := <<"levels">>,<<"from_ms">> := F,<<"to_ms">> := T},_) -> ba_audio_observer:level_history(F,T);
value(#{<<"read">> := <<"summary">>,<<"from_ms">> := F,<<"to_ms">> := T},_) -> {ok,ba_device_summary:own(F,T)};
value(#{<<"read">> := <<"endpoints">>},_) -> ba_audio_endpoints:own();
value(#{<<"read">> := <<"help">>}=Read,_) -> swarm_report_helpers:help(Read);
value(#{<<"read">> := <<"state">>},_) -> state();
value(#{<<"read">> := <<"capabilities">>,<<"metrics">> := false},_) -> {ok,ba_session_device_handler:capabilities(false)};
value(#{<<"read">> := <<"capabilities">>},Peer) -> {ok,capabilities(Peer)};
value(#{<<"read">> := <<"inspect">>}=Read,_) -> read_log(Read).

%% The requester checks what came back as the old link protocol did.
check_reply(_,#{<<"error">> := Reason}) -> true=?MODULE:error(Reason),{error,binary_to_existing_atom(Reason)};
check_reply(#{<<"read">> := <<"streams">>,<<"before">> := Before},#{<<"ok">> := V}) ->
    ok=ba_stream_history:validate(V,Before),{ok,V};
check_reply(#{<<"read">> := <<"joins">>}=Read,Reply) -> swarm_inspection:check_joins(Read,Reply);
check_reply(#{<<"read">> := <<"levels">>,<<"from_ms">> := F,<<"to_ms">> := T},#{<<"ok">> := V}) ->
    ok=ba_level_history:validate(V,F,T),{ok,V};
check_reply(#{<<"read">> := <<"summary">>},#{<<"ok">> := V}) -> ok=ba_device_summary:validate(V),{ok,V};
check_reply(#{<<"read">> := <<"endpoints">>},#{<<"ok">> := V}) -> ok=ba_audio_endpoints:validate(V),{ok,V};
check_reply(#{<<"read">> := <<"help">>},#{<<"ok">> := #{<<"part">> := Packed}}) ->
    #{rows := Rows}=Part=swarm_report_helpers:decode(Packed),
    [ok=ba_device_summary:validate(V) || {_,_,V} <- Rows],{ok,Part};
check_reply(#{<<"read">> := <<"state">>},#{<<"ok">> := V}) -> ok=validate_state(V),{ok,V};
check_reply(#{<<"read">> := <<"inspect">>},#{<<"ok">> := V}) -> ok=swarm_inspection:validate_reply(V),{ok,V};
check_reply(#{<<"read">> := <<"capabilities">>},#{<<"ok">> := V}) -> ok=valid_capabilities(V),{ok,V}.

%% Session-wide replies are limited to the public capability fields.
valid_public_capabilities(Caps) ->
    true=maps:without([<<"device_name">>,<<"instance">>,<<"revision">>,<<"playback_control">>,<<"audio">>],Caps)=:=#{},
    maps:foreach(fun(_,Row) -> swarm_json:exact(Row,[<<"consent">>,<<"state">>,<<"available">>]) end,maps:get(<<"audio">>,Caps,#{})),
    valid_capabilities(Caps).

%% Capabilities with their bounded diagnostics (was the link protocol's check).
valid_capabilities(P) ->
    swarm_json:exact(P,[<<"instance">>,<<"revision">>]++[K || K <- [<<"audio">>,<<"device_name">>,<<"audio_diagnostics">>,
        <<"audio_trace">>,<<"audio_meters">>,<<"playback_control">>],maps:is_key(K,P)]),
    case maps:find(<<"playback_control">>,P) of error -> ok;{ok,Offer} -> true=lists:member(Offer,[<<"always">>,<<"ask">>]) end,
    case maps:find(<<"audio_meters">>,P) of error -> ok;{ok,Meters} -> ba_audio_diagnostics:validate_meters(Meters) end,
    case maps:find(<<"audio_trace">>,P) of error -> ok;{ok,Trace} -> ba_audio_diagnostics:validate_trace(Trace) end,
    case maps:find(<<"audio_diagnostics">>,P) of error -> ok;{ok,D} -> ba_audio_diagnostics:validate(D) end,
    case maps:find(<<"device_name">>,P) of error -> ok;{ok,Name} -> text(Name,256) end,
    case maps:find(<<"audio">>,P) of
        {ok,Audio} ->
            swarm_json:exact(Audio,[<<"speaker">>,<<"microphone">>,<<"broadcast">>]),
            maps:foreach(fun(_,Entry) ->
                Extra=[<<"error">>,<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"meter_stage">>,<<"blocks">>,<<"frames">>,<<"dropped">>],
                swarm_json:exact(Entry,[<<"consent">>,<<"state">>,<<"available">>]++[K || K <- Extra,maps:is_key(K,Entry)]),
                [begin V=maps:get(K,Entry),true=is_number(V) andalso V>= -96 andalso V=<48 end || K <- [<<"peak_db">>,<<"rms_db">>],maps:is_key(K,Entry)],
                [true=swarm_json:count(maps:get(K,Entry)) || K <- [<<"meter_age_ms">>,<<"blocks">>,<<"frames">>,<<"dropped">>],maps:is_key(K,Entry)],
                case maps:find(<<"meter_stage">>,Entry) of error -> ok;{ok,Stage} -> true=lists:member(Stage,[<<"capture">>,<<"receive_max">>,<<"output_submitted">>]) end,
                case maps:find(<<"error">>,Entry) of error -> ok;{ok,Error} -> text(Error,256) end,
                true=is_boolean(maps:get(<<"consent">>,Entry)),true=is_boolean(maps:get(<<"available">>,Entry)),
                State=maps:get(<<"state">>,Entry),true=is_binary(State) andalso byte_size(State)=<64
            end,Audio);
        error -> ok
    end,
    true=swarm_hex:valid(maps:get(<<"instance">>,P),32),true=swarm_json:count(maps:get(<<"revision">>,P)),ok.
text(B,N) -> true=is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<N,true=is_list(unicode:characters_to_list(B)),ok.
