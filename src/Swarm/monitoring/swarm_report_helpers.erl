%% Neighbours that read parts of a report summary for the asking Device
%% (docs/PROXIES.md). A job is an ordinary read addressed to a helper, so the
%% helper's Inspect setting decides whether it helps this asker. A target sees
%% only the helper: until the asker's signed request travels with the job, this
%% is for tests only and off unless the application setting report_helpers is on.
-module(swarm_report_helpers).
-export([collect/3,help/1,valid/1,decode/1]).
-ifdef(TEST).
-export([collect/4,encode/1]).
-endif.
%% Device IDs in one job: what fits in a signed request.
-define(PART,8).
%% A helper's time for its reads, inside the asker's wait for a read.
-define(HELP_MS,5000).
-define(UNPACKED_MAX,262144).

%% {Part, Devices answered through helpers}. Devices a helper did not get an
%% answer from are read directly, as all are when no helper takes part.
collect(Read,Devices,Deadline) ->
    Ask=fun(Id,What) -> swarm_inspection:ask(Id,What,Deadline-erlang:monotonic_time(millisecond)) end,
    collect(Read,Devices,helpers(Devices),Ask).

collect(Read,Devices,[],Ask) -> {direct(Read,Devices,Ask),0};
collect(Read,Devices,Helpers,Ask) ->
    Names=maps:from_list([{Id,Name} || #{id := Id,name := Name} <- Devices]),
    Jobs=lists:enumerate(chunks([Id || #{id := Id} <- Devices])),
    Results=swarm_parallel:map(fun({N,Ids}) ->
        Helper=lists:nth(1+(N-1) rem length(Helpers),Helpers),
        Ask(Helper,Read#{<<"read">> := <<"help">>,<<"devices">> => pack(Ids)})
    end,Jobs,length(Helpers)),
    {Parts,Missed}=lists:foldl(fun({{_,Ids},Result},{Parts,Missed}) ->
        case Result of
            {ok,Part} ->
                %% Only assigned IDs count; a Device that failed is read again.
                Theirs=accept(Part,Ids,Names),
                Got=[Id || {_,Id,_} <- maps:get(rows,Theirs)],
                {[Theirs|Parts],(Ids--Got)++Missed};
            {error,_} -> {Parts,Ids++Missed}
        end
    end,{[],[]},Results),
    Direct=direct(Read,[D || #{id := Id}=D <- Devices,lists:member(Id,Missed)],Ask),
    Through=lists:sum([maps:get(answered,P) || P <- Parts]),
    {swarm_session_report:combine([Direct|Parts]),Through}.

direct(Read,Devices,Ask) ->
    swarm_session_report:part(swarm_session_report:parallel(fun(Id) -> Ask(Id,Read) end,Devices)).

helpers(Devices) ->
    case swarm_settings:app(report_helpers,false) of
        true ->
            Near=[Id || #{id := Id} <- Devices,swarm_direct_path:connected(Id)],
            lists:sublist(Near,swarm_collection_limits:limit(history));
        false -> []
    end.

chunks([]) -> [];
chunks(Ids) when length(Ids)=<?PART -> [Ids];
chunks(Ids) -> {Part,Rest}=lists:split(?PART,Ids),[Part|chunks(Rest)].
pack(Ids) -> iolist_to_binary([binary:decode_hex(Id) || Id <- Ids]).

%% What the helper said about the Devices it was given, under the asker's names.
%% A part with a row for another Device is not used at all: its faults and
%% changes cannot be told apart.
accept(#{rows := Rows,faults := Faults,changes := Changes}=Part,Ids,Names) ->
    Theirs=[Id || {_,Id,_} <- Rows],
    Mentioned=[D || #{<<"device">> := D} <- Faults++Changes],
    case lists:all(fun(Id) -> lists:member(Id,Ids) end,Theirs++Mentioned) andalso lists:usort(Theirs)=:=lists:sort(Theirs) of
        true ->
            Named=fun(#{<<"device">> := Id}=Row) -> Row#{<<"device">> := maps:get(Id,Names,Id)} end,
            Part#{answered := length(Rows),rows := [{maps:get(Id,Names),Id,V} || {_,Id,V} <- Rows],
                  bad := [],faults := [Named(F) || F <- Faults],changes := [Named(C) || C <- Changes]};
        false -> Part#{answered := 0,rows := [],bad := [],faults := [],faults_count := 0,changes := [],changes_count := 0}
    end.

%% ---- The helper -----------------------------------------------------------------
help(#{<<"from_ms">> := From,<<"to_ms">> := To,<<"devices">> := Packed}) ->
    case swarm_settings:app(report_helpers,false) of
        false -> {error,refused};
        true ->
            Devices=[#{name => Id,id => Id} || <<D:32/binary>> <= Packed,Id <- [binary:encode_hex(D)]],
            Read=#{<<"read">> => <<"summary">>,<<"from_ms">> => From,<<"to_ms">> => To},
            Deadline=erlang:monotonic_time(millisecond)+?HELP_MS,
            Run=fun() ->
                Ask=fun(Id) -> swarm_inspection:ask(Id,Read,Deadline-erlang:monotonic_time(millisecond)) end,
                {ok,#{<<"part">> => encode(swarm_session_report:part(swarm_session_report:parallel(Ask,Devices)))}}
            end,
            case swarm_collection_limits:run(collection,Run) of
                {ok,_}=Done -> Done;
                {error,_} -> {error,unavailable}
            end
    end.

valid(#{<<"from_ms">> := F,<<"to_ms">> := T,<<"devices">> := D}=R) when map_size(R)=:=3 ->
    true=swarm_json:count(F) andalso swarm_json:count(T) andalso F=<T,
    true=is_binary(D) andalso byte_size(D)>0 andalso byte_size(D)=<?PART*32 andalso byte_size(D) rem 32=:=0,
    ok.

%% ---- A part on the wire: compressed JSON ----------------------------------------
encode(#{answered := N,rows := Rows,faults := Faults,faults_count := FN,changes := Changes,changes_count := CN}) ->
    zlib:gzip(json:encode(#{<<"answered">> => N,<<"rows">> => [[Id,V] || {_,Id,V} <- Rows],
                            <<"faults">> => Faults,<<"faults_count">> => FN,
                            <<"changes">> => Changes,<<"changes_count">> => CN})).

%% Raises on anything else; the caller validates each row's summary.
decode(Packed) ->
    #{<<"answered">> := N,<<"rows">> := Rows,<<"faults">> := Faults,<<"faults_count">> := FN,
      <<"changes">> := Changes,<<"changes_count">> := CN}=json:decode(unpack(Packed)),
    true=swarm_json:count(N) andalso swarm_json:count(FN) andalso swarm_json:count(CN)
        andalso length(Rows)=<?PART andalso FN>=length(Faults) andalso CN>=length(Changes),
    true=lists:all(fun(#{<<"device">> := D,<<"missing_frames">> := M}) -> is_binary(D) andalso is_integer(M) end,Faults),
    true=lists:all(fun(#{<<"device">> := D,<<"at_ms">> := At}) -> is_binary(D) andalso is_integer(At) end,Changes),
    #{answered => N,rows => [{Id,Id,V} || [Id,V] <- Rows],bad => [],
      faults => Faults,faults_count => FN,changes => Changes,changes_count => CN}.

unpack(Packed) ->
    Z=zlib:open(),
    try
        ok=zlib:inflateInit(Z,31),
        inflate(Z,zlib:safeInflate(Z,Packed),[],0)
    after zlib:close(Z) end.
inflate(Z,{Next,Out},Done,Size) ->
    Total=Size+iolist_size(Out),
    true=Total=<?UNPACKED_MAX,
    case Next of
        continue -> inflate(Z,zlib:safeInflate(Z,[]),[Done,Out],Total);
        finished -> iolist_to_binary([Done,Out])
    end.
