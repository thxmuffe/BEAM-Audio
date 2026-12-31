%% Device selection, network commands and paged inspection.
-module(swarm_cli).
-export([act/2,list_devices/2,inspect_device/1,inspect_session/1,download_log/1,inspect_events/2,
         get_devices/1,get_session/1,invitation/1,leave/1,join/1,new_session/1,history_action/2,forget_session/1,neighbours/1,call_device/1,group/1]).
-export([request/2,timeout/1,emit/1,session_source/1,list_origin/1,selected/2,
         names/1,one_name/1,scalar/2,fail/2,history_target/1,remaining/1]).

list_devices(A,Print) ->
    case list_origin(A) of
        none -> case maps:get(json,A,false) of true -> emit([]);false -> io:put_chars("No local Devices are running.\n") end;
        Name -> list_devices(Name,A,Print)
    end.
list_origin(#{devicename := _}=A) -> one_name(A);
list_origin(_) ->
    Running=ba_cli_store:names(),
    Preferred=["CLI"]++[N || N <- Running,lists:prefix("ba-monitor-",N)]++["AVOIN"]++Running,
    live_list_origin(lists:uniq(Preferred)).
live_list_origin([]) -> none;
live_list_origin([N|Rest]) ->
    try request(N,#{<<"method">> => <<"snapshot">>}),N
    catch throw:{cli_error,_,_} -> live_list_origin(Rest) end.
list_devices(Name,A,Print) ->
    Timing=#{<<"die_off_ms">> => maps:get(die_off,A),<<"t_max_ms">> => maps:get(t_max,A)},
    case maps:get(json,A,false) of
        true ->
            R=request(Name,Timing#{<<"method">> => <<"session_devices">>}),
            Rows=maps:get(<<"result">>,R),
            emit(case maps:find(select,A) of
                {ok,Re} when is_list(Rows) -> [Row || Row <- Rows,selected(Re,maps:get(<<"name">>,Row,<<>>))];
                _ -> Rows
            end);
        false -> Print(Name,maps:merge(Timing,maps:with([select],A)))
    end.
%% --select: the Session answers a "devices" request with every Device's name
%% (swarm_collection); a Device is selected when its name matches the expression.
selected(Re,Name) ->
    Text=unicode:characters_to_list(Name),
    try re:run(Text,pattern(Re),[unicode,{capture,none}])=:=match
    catch error:_ -> fail(2,<<"--select is not a valid regular expression.">>) end.
pattern([$/|Rest]=Re) -> case lists:last(Rest) of $/ -> lists:droplast(Rest);_ -> Re end;
pattern(Re) -> Re.
select_local(Re) ->
    case [N || N <- ba_cli_store:names(),selected(Re,list_to_binary(N))] of
        [] -> fail(1,#{error => no_matching_device,select => list_to_binary(Re)});
        Ns -> Ns
    end.

session_source(#{devicename := _}=A) -> one_name(A);
session_source(_) ->
    case [N || N <- ba_cli_store:names(),lists:prefix("ba-monitor-",N)] of
        [N] -> N;
        [] -> fail(2,<<"Start beamaudio monitor first, or supply --devicename to join that Device's Session.">>);
        _ -> fail(2,<<"Several Monitors are running. Supply --devicename.">>)
    end.
request(N,Command) ->
    case ba_cli_store:read(N) of
        {ok,R} -> case swarm_cli_device:call(R,Command) of
            {ok,#{<<"error">> := null}=Reply} -> Reply;
            {ok,Reply} -> fail(1,#{device => list_to_binary(N),error => maps:get(<<"error">>,Reply,<<"Device failed.">>)});
            %% econnrefused with a live runtime: its endpoint is busy with an earlier request.
            {error,Why} -> fail(1,#{device => list_to_binary(N),reason => iolist_to_binary(io_lib:format("~0p",[Why])),
                error => <<"Device endpoint unavailable; runtime may have stopped. Run beamaudio ui to reopen the web Device; if its runtime is still alive, inspect runtime.log.">>})
        end;
        {error,R} -> fail(1,#{device => list_to_binary(N),error => R})
    end.

history_target(A) ->
    Name=inspect_origin(A),
    Id=case maps:find(deviceid,A) of
        {ok,Text} -> inspect_id(Name,Text);
        error -> maps:get(<<"device">>,request(Name,#{<<"method">> => <<"snapshot">>}))
    end,
    {Name,Id}.

inspect_events(joins,A) ->
    Build=fun(Id,_,Rows) -> swarm_join_metrics:graph([R#{<<"device">> => Id} || R <- Rows]) end,
    inspect_events({<<"joins_before">>,<<"joins">>,<<"join_graph">>,Build},A);
inspect_events({_,Read,_,_}=Type,A) ->
    {Name,Id}=history_target(A),
    Cursor=case {maps:find(after_seq,A),maps:find(history_id,A)} of
        {error,error} -> #{};
        {{ok,N},{ok,H}} when Read=:=<<"joins">> ->
            History=string:uppercase(unicode:characters_to_binary(H)),
            swarm_hex:valid(History,16) orelse fail(2,<<"Invalid history ID.">>),
            #{<<"after_seq">> => N,<<"history_id">> => History};
        _ -> fail(2,<<"Use --after-seq and --history-id together.">>)
    end,
    Since=case map_size(Cursor) of 0 -> maps:get(since_ms,A);_ -> 0 end,
    event_pages(Type,Name,Id,maps:get(before_seq,A,swarm_json:max_count()),Since,undefined,Cursor,
                maps:get(max_pages,A,infinity)).

remaining(infinity) -> infinity;
remaining(N) -> N-1.

event_pages(Type,Name,Id,Before,Since,Previous,Cursor,Left) ->
    {Field,Read,GraphKey,Build}=Type,
    Query=maps:merge(#{<<"method">> => <<"inspect">>,<<"device">> => Id,Field => Before},Cursor),
    case request(Name,Query) of
        #{<<"error">> := null,<<"result">> := #{<<"events">> := Rows,<<"more">> := More}=Page} ->
            {ok,Page}=swarm_reads:check_reply(#{<<"read">> => Read,<<"before">> => Before},#{<<"ok">> => Page}),
            History=maps:get(<<"history_id">>,Page),
            Previous=:=undefined orelse Previous=:=History orelse fail(1,<<"History restarted.">>),
            Graph=Build(Id,Page,Rows),
            emit((maps:remove(<<"events">>,Page))#{<<"device">> => Id,GraphKey => Graph}),
            case More andalso Left=/=1 andalso maps:get(<<"at_ms">>,lists:last(Rows))>=Since of
                true -> event_pages(Type,Name,Id,maps:get(<<"seq">>,lists:last(Rows)),Since,History,Cursor,remaining(Left));
                false -> ok
            end;
        #{<<"error">> := Error} when Error=/=null -> fail(1,Error);
        _ -> fail(1,<<"Device did not return event history. Check both runtime versions.">>)
    end.

inspect_device(A) ->
    Name=inspect_origin(A),
    State=maps:get(state,A,false),
    case {maps:find(deviceid,A),State} of
        {error,false} -> emit(request(Name,#{<<"method">> => <<"snapshot">>}));
        {Target,_} ->
            Id=case Target of
                {ok,Text} -> inspect_id(Name,Text);
                error -> maps:get(<<"device">>,request(Name,#{<<"method">> => <<"snapshot">>}))
            end,
            Reply=request(Name,#{<<"method">> => <<"inspect">>,<<"device">> => Id,<<"state">> => State}),
            case {State,Reply} of
                {true,#{<<"error">> := null,<<"result">> := View}} ->
                    try {ok,View}=swarm_reads:check_reply(#{<<"read">> => <<"state">>},#{<<"ok">> => View})
                    catch error:_ -> fail(1,<<"The runtime did not return a Device state view; rebuild and restart it.">>) end,
                    emit(View);
                {true,#{<<"error">> := Error}} -> fail(1,Error);
                _ -> emit(Reply)
            end
    end.
inspect_origin(#{devicename := _}=A) -> one_name(A);
inspect_origin(#{select := _}=A) -> one_name(A);
inspect_origin(_) ->
    case ba_cli_store:names() of
        [Name] -> Name;
        _ -> fail(2,<<"Supply --devicename to select a local Device.">>)
    end.
inspect_id(Name,Text) ->
    Prefix=unicode:characters_to_binary(string:uppercase(Text)),Size=byte_size(Prefix),
    case swarm_hex:valid(Prefix,Size) andalso Size=<64 of
        true when Size=:=64 -> Prefix;
        true ->
            R=request(Name,#{<<"method">> => <<"snapshot">>}),
            Ids=[maps:get(<<"device">>,R,<<>>)|[Id || #{<<"id">> := Id} <- maps:get(<<"devices">>,R,[])]],
            case lists:usort([Id || Id <- Ids,binary:match(Id,Prefix)=:={0,Size}]) of
                [Id] -> Id;
                [] -> fail(1,<<"No known Device matches that ID prefix.">>);
                _ -> fail(2,<<"Several Devices match. Supply a longer ID prefix.">>)
            end;
        false -> fail(2,<<"Supply a hexadecimal Device ID or prefix.">>)
    end.
inspect_session(A) ->
    Id=list_to_binary(maps:get(sessionid,A)),
    Candidates=case maps:find(devicename,A) of {ok,_} -> names(A);error -> ba_cli_store:names() end,
    Views=[R || N <- Candidates,R <- [request(N,#{<<"method">> => <<"snapshot">>})],maps:get(<<"session">>,maps:get(<<"session">>,R,#{}),null)=:=Id],
    case Views of [] -> fail(1,<<"No running authorized local view of that Session. Supply --devicename when needed.">>);_ -> emit(#{session => Id,views => Views}) end.
download_log(A) ->
    Text=case maps:find(deviceid,A) of {ok,Id} -> Id;error -> fail(2,<<"Supply --deviceid.">>) end,
    Name=inspect_origin(A),Peer=inspect_id(Name,Text),
    Query=#{<<"method">> => <<"inspect">>,<<"device">> => Peer,<<"log">> => list_to_binary(maps:get(log,A)),
            <<"offset">> => 0,<<"length">> => swarm_inspection:chunk_size()},
    Metadata=log_chunk(Name,Query),Size=maps:get(<<"size">>,Metadata),
    Offset=max(0,Size-maps:get(tail,A,Size)),
    StartQuery=Query#{<<"offset">> := Offset,<<"version">> => maps:get(<<"version">>,Metadata)},
    First=case Offset of 0 -> Metadata;_ -> log_chunk(Name,StartQuery) end,
    Path=maps:get(output,A),
    case file:open(Path,[write,binary,exclusive]) of
        {ok,F} ->
            ok=file:change_mode(Path,8#600),
            try
                Version=maps:get(<<"version">>,First),
                copy_log(Name,StartQuery,First,F,Size,Version),
                emit(#{file => list_to_binary(Path),bytes => Size-Offset,offset => Offset})
            catch Class:Reason:Stack -> file:close(F),file:delete(Path),erlang:raise(Class,Reason,Stack)
            after file:close(F) end;
        {error,R} -> fail(1,#{error => R,file => list_to_binary(Path)})
    end.
log_chunk(Name,Query) ->
    case request(Name,Query) of
        #{<<"error">> := null,<<"result">> := Data} -> ok=swarm_inspection:validate_reply(Data),Data;
        #{<<"error">> := Error} -> fail(1,Error)
    end.
copy_log(Name,Query,Chunk,F,Size,Version) ->
    case maps:get(<<"version">>,Chunk)=:=Version andalso maps:get(<<"size">>,Chunk)>=Size of
        false -> fail(1,<<"Log rotated or was truncated during download; retry.">>);
        true -> ok
    end,
    Offset=maps:get(<<"offset">>,Query),Data=base64:decode(maps:get(<<"data">>,Chunk)),
    Count=min(byte_size(Data),Size-Offset),
    ok=file:write(F,binary:part(Data,0,Count)),Next=Offset+Count,
    case Next>=Size of
        true -> ok;
        false when Count>0 ->
            Q=Query#{<<"offset">> := Next,<<"length">> := min(swarm_inspection:chunk_size(),Size-Next),<<"version">> => Version},
            copy_log(Name,Q,log_chunk(Name,Q),F,Size,Version);
        false -> fail(1,<<"Log ended before its reported size; retry.">>)
    end.
leave(#{group := _,all := true}) -> fail(2,<<"A group leaves its current Sessions; drop --all.">>);
leave(#{group := _,session := _}) -> fail(2,<<"A group leaves its current Sessions; drop --session.">>);
leave(#{group := _}=A) -> act(A,[#{<<"method">> => <<"leave_session">>}]);
leave(#{all := true,session := _}) -> fail(2,<<"Name one Session or all, not both.">>);
leave(#{all := true}=A) ->
    Name=one_name(A),
    emit([leave(Name,Tab) || Tab <- open_sessions(Name)]);
leave(#{session := Text}=A) ->
    Name=one_name(A),Session=session_id(list_to_binary(Text)),
    case [Tab || #{<<"session">> := Id}=Tab <- open_sessions(Name),Id=:=Session] of
        [Tab] -> emit(leave(Name,Tab));
        [] -> fail(1,<<"This Device has no such Session open.">>)
    end;
leave(A) -> emit(request(one_name(A),#{<<"method">> => <<"leave_session">>})).
leave(Name,#{<<"id">> := Slot}) -> request(Name,#{<<"method">> => <<"leave_session">>,<<"session">> => Slot}).
open_sessions(Name) ->
    #{<<"sessions">> := Tabs}=request(Name,#{<<"method">> => <<"list_sessions">>}),
    [Tab || #{<<"session">> := Id}=Tab <- Tabs,is_binary(Id)].
session_id(<<"beamaudio://",_/binary>>=Link) ->
    try swarm_invitation:parse_invitation(Link) of {_,#{<<"session">> := Id}} -> Id
    catch _:_ -> fail(2,<<"Invalid Session link.">>) end;
session_id(Id) -> string:uppercase(Id).

get_devices(A) ->
    R=request(one_name(A),#{<<"method">> => <<"session_devices">>}),
    emit(maps:get(<<"result">>,R)).

invitation(A) ->
    R=request(one_name(A),#{<<"method">> => <<"invitation">>}),
    scalar(maps:get(<<"result">>,R),A).

get_session(A) ->
    R=request(one_name(A),#{<<"method">> => <<"snapshot">>}),
    case maps:get(<<"session">>,maps:get(<<"session">>,R),null) of null -> fail(1,<<"Device has no active Session.">>);Id -> Id end.
%% The selected Device joins a Session by its link.
join(#{group := _}=A) ->
    act(A,[join_command(A)]);
join(A) ->
    emit(request(one_name(A),(join_command(A))#{<<"allow_remote_control">> => maps:get(allowremote,A,false)})).
join_command(A) -> #{<<"method">> => <<"join_session">>,<<"invitation">> => list_to_binary(maps:get(link,A))}.
%% --group: the same commands, for everyone in the group's Session.
act(#{group := Group}=A,Commands) ->
    emit(request(one_name(A),#{<<"method">> => <<"group_send">>,<<"group">> => list_to_binary(Group),
                               <<"commands">> => Commands})).
%% A local name for one Session's link (swarm_remote_groups): --from saves it,
%% otherwise the saved groups are printed.
group(#{from := [_|_]=Link}=A) ->
    emit(request(one_name(A),#{<<"method">> => <<"group_set">>,<<"group">> => list_to_binary(maps:get(name,A)),
                               <<"link">> => list_to_binary(Link)}));
group(A) -> emit(maps:get(<<"result">>,request(one_name(A),#{<<"method">> => <<"group_list">>}))).
%% A new Session on the selected Device; its link is printed. Nothing else changes.
new_session(A) ->
    N=one_name(A),
    request(N,#{<<"method">> => <<"create_session">>,<<"name">> => list_to_binary(maps:get(sessionname,A)),
                <<"receptions">> => [swarm_invitation:default_reception()]}),
    R=request(N,#{<<"method">> => <<"invitation">>}),
    scalar(maps:get(<<"result">>,R),A).
history_action(A,Method) ->
    N=one_name(A),R=request(N,#{<<"method">> => <<"snapshot">>}),
    emit(request(N,#{<<"method">> => Method,
        <<"expected_revision">> => maps:get(<<"revision">>,maps:get(<<"configuration">>,R)),
        <<"request_id">> => swarm_hex:random(16)})).

forget_session(A) ->
    Id=list_to_binary(maps:get(sessionid,A)),
    case swarm_hex:valid(Id,32) of
        true -> emit(request(one_name(A),#{<<"method">> => <<"forget_saved_session">>,<<"entry">> => Id}));
        false -> fail(2,<<"Supply a Session ID of 32 hexadecimal characters.">>)
    end.

neighbours(#{words := Words}=A) ->
    Name=one_name(A),
    View=fun() -> maps:get(<<"result">>,request(Name,#{<<"method">> => <<"neighbourhoods">>})) end,
    Set=fun(Prefs) -> maps:get(<<"result">>,request(Name,#{<<"method">> => <<"set_neighbourhoods">>,
                                                          <<"preferences">> => Prefs})) end,
    emit(case Words of
        [] -> View();
        ["reset"] -> Set(#{});
        ["prefer",Text] ->
            Prefs=maps:get(<<"preferences">>,View()),
            Set(Prefs#{<<"prefer">> => [neighbour_id(Name,Text)]});
        [Op,Text] when Op=:="avoid";Op=:="allow" ->
            request(Name,#{<<"method">> => <<"avoid_device">>,<<"device">> => neighbour_id(Name,Text),
                           <<"avoid">> => Op=:="avoid"}),
            View();
        _ -> fail(2,<<"Use neighbours [avoid ID | allow ID | prefer ID | reset].">>)
    end).

%% Resolve from the local snapshot only. A forgotten peer may have no row.
neighbour_id(_,[]) -> fail(2,<<"Supply a Device name or ID.">>);
neighbour_id(Name,Text) ->
    Raw=unicode:characters_to_binary(Text),Prefix=string:uppercase(Raw),
    case swarm_hex:valid(Prefix,64) of
        true -> Prefix;
        false ->
            Snap=request(Name,#{<<"method">> => <<"snapshot">>}),
            Rows=maps:get(<<"devices">>,Snap,[]),
            Ids=maps:get(<<"avoided_neighbours">>,Snap,[])++[Id || #{<<"id">> := Id} <- Rows],
            Matches=[Id || #{<<"id">> := Id,<<"name">> := N} <- Rows,N=:=Raw]++
                    [Id || Id <- Ids,binary:match(Id,Prefix)=:={0,byte_size(Prefix)}],
            case lists:usort(Matches) of
                [Id] -> Id;
                _ -> fail(2,<<"Supply a unique known Device name or ID.">>)
            end
    end.

call_device(A) ->
    Data=case maps:get(request,A) of
        "-" ->
            ok=io:setopts(standard_io,[binary,{encoding,utf8}]),
            case io:get_chars(standard_io,"",16385) of
                Bytes when is_binary(Bytes) -> Bytes;
                _ -> fail(2,<<"Supply one Device API JSON object on standard input.">>)
            end;
        Text -> unicode:characters_to_binary(Text)
    end,
    case byte_size(Data)=<16384 of true -> ok;false -> fail(2,<<"Device API JSON requests are limited to 16 KiB.">>) end,
    Command=try json:decode(Data) of
        #{<<"method">> := Method}=R when is_binary(Method) ->
            case lists:member(Method,device_api:methods(owner)) andalso not maps:is_key(<<"instance">>,R) of
                true -> R;
                false -> fail(2,<<"Use a public Device method from 'beamaudio get methods'; instance credentials are managed by the CLI.">>)
            end;
        _ -> fail(2,<<"Supply a JSON object with a method string.">>)
    catch error:_ -> fail(2,<<"Invalid Device API JSON.">>) end,
    case A of
        #{group := _} -> act(A,[Command]);
        _ -> emit(request(one_name(A),Command))
    end.

names(#{select := _,devicename := _}) -> fail(2,<<"Use --devicename or --select, not both.">>);
names(#{select := Re}) -> select_local(Re);
names(A) ->
    case maps:find(devicename,A) of
        {ok,N} -> Ns=string:split(N,",",all),case Ns=/=[] andalso lists:all(fun ba_cli_store:valid_name/1,Ns) of true -> lists:usort(Ns);false -> fail(2,<<"Use Device names of 1–48 letters/digits, underscore or dash."/utf8>>) end;
        %% Without --devicename the CLI and the web app use the same Device.
        error -> ["AVOIN"]
    end.
one_name(A) -> case names(A) of [N] -> N;_ -> fail(2,<<"This command needs exactly one Device name.">>) end.
timeout(A) ->
    Text=maps:get(timeout,A,"120s"),
    try
        {match,[Digits|Units]}=re:run(Text,"^([0-9]+)(ms|s)?$",[{capture,all_but_first,list}]),
        N=list_to_integer(Digits)*case Units of ["ms"] -> 1;_ -> 1000 end,
        true=N>0 andalso N=<600000,N
    catch _:_ -> fail(2,<<"Timeout must be 1ms–600s, e.g. 120s."/utf8>>) end.
scalar(V,#{json := true}) -> emit(V);
scalar(V,_) when is_binary(V) -> io:put_chars([V,$\n]);
scalar(_,_) -> fail(1,<<"No value available.">>).
emit(Value) -> io:put_chars([json:encode(Value),$\n]).
fail(Code,#{error := _}=Detail) -> throw({cli_error,Code,Detail});
fail(Code,R) -> throw({cli_error,Code,#{error => R}}).
