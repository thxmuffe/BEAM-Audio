%% Console projection of ordinary Session-member observations. No PCM or audio I/O.
-module(ba_cli_monitor).
-export([run/2,print_once/2,render/1,render/2,streams/1]).
-ifdef(TEST).
-export([refresh_rates/3]).
-endif.
run(#{createsession := true}=A,Root) -> ba_cli:emit(create(A,Root));
run(#{streams := true}=A,Root) ->
    Name=case maps:find(devicename,A) of {ok,N} -> N;error -> choose(A,Root) end,
    ba_cli:emit(streams(collect_graph(Name,A,<<"Stream">>)));
run(#{output := "graph"}=A,_) -> graph(ba_cli:session_source(A),A);
run(A,Root) ->
    _=ba_cli:timeout(A),
    Name=case maps:find(devicename,A) of
        {ok,Selected} ->
            _=ba_cli:request(Selected,#{<<"method">> => <<"snapshot">>}),
            remember_local(Selected,A),
            Selected;
        error ->
            io:put_chars(standard_error,"Connecting CLI to the Session (audio stays disabled)...\n"),
            choose(A,Root)
    end,
    hold(Name,A),
    loop(Name,A#{snapshot_path => ba_cli_store:monitor_snapshot_path(Name)},#{}).

%% --hold: this process keeps the Device's hold connection open while it runs.
hold(Name,#{hold := true}) ->
    Held=case ba_cli_store:read(Name) of
        {ok,Record} -> ba_cli_device:hold(Record);
        _ -> {error,not_running}
    end,
    case Held of
        {ok,_} -> ok;
        {error,_} -> io:put_chars(standard_error,"This Device cannot be held and keeps running after the monitor. Restart it to update it.\n")
    end;
hold(_,_) -> ok.

%% One row per open device pair and audio stream; replacement ICE attempts
%% can temporarily produce duplicate graph edges for the same stream.
streams(#{<<"stream_graph">> := #{<<"edges">> := Edges}}) ->
    lists:usort([#{provider => Provider,receiver => Receiver,ssrc => Ssrc} ||
        #{<<"provider">> := Provider,<<"listener">> := Receiver,<<"open">> := true,
          <<"provider_endpoint">> := #{<<"ssrc">> := Ssrc}} <- Edges,is_integer(Ssrc),Ssrc>0]).
%% A new Session for tests and labs: an audio-less Monitor Device creates it.
%% Later commands find it as the one running ba-monitor-*.
create(A,Root) ->
    case observers() of
        [] -> ok;
        Running -> fail(iolist_to_binary(["A Monitor is already running (",lists:join(", ",Running),"). Stop it first."]))
    end,
    Name="ba-monitor-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(4))),
    _=ba_cli:new_device((maps:with([reception,timeout,relay_only],A))#{devicename => Name,createsession => true,enable => "",
        until => "admitted"},Root),
    R=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
    #{device => list_to_binary(Name),session => maps:get(<<"session">>,maps:get(<<"session">>,R))}.
collect_graph(Name,A,Kind) ->
    Ms=ba_cli:timeout(#{timeout => maps:get(wait,A,"10s")}),
    Ms=<ba_quiescence:max_ms() orelse fail(<<Kind/binary," collection wait must be at most 120s.">>),
    maps:get(<<"result">>,ba_cli:request(Name,
        #{<<"method">> => <<"session_connection_graph">>,<<"t_max_ms">> => Ms})).

%% A plain collection waits its full duration and returns available reports.
%% With --until, collect again until the condition holds or --wait passes.
graph(Name,#{watch := true}=A) ->
    watch(Name,maps:get(expect,A,undefined),erlang:monotonic_time(millisecond)+ba_cli:timeout(#{timeout => maps:get(wait,A,"30s")}));
graph(Name,A) ->
    Expect=maps:get(expect,A,undefined),
    Collect=fun() -> ba_cli_graph:coverage(maps:get(<<"result">>,ba_cli:request(Name,
        #{<<"method">> => <<"session_connection_graph">>})),Expect) end,
    case maps:find(until,A) of
        error ->
            Graph=ba_cli_graph:coverage(collect_graph(Name,A,<<"Graph">>),Expect),
            ba_cli:emit(Graph),
            Expect=:=undefined orelse complete(Graph) orelse halt(1);
        {ok,Until} ->
            Snapshot=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
            Search=maps:get(<<"neighbour_search">>,maps:get(<<"session">>,Snapshot),#{}),
            Context=#{monitor => maps:get(<<"device">>,Snapshot),expect => Expect,
                      target => maps:get(<<"target">>,Search,ba_neighbours:default_target())},
            Started=erlang:monotonic_time(millisecond),
            graph_until(Collect,Until,Context,Started,Started+ba_cli:timeout(#{timeout => maps:get(wait,A,"120s")}),1)
    end.
complete(#{<<"coverage">> := #{<<"complete">> := Done}}) -> Done.

%% Renew the short lease each second so Devices stop soon after the watch ends.
watch(Name,Expect,Deadline) ->
    Graph=ba_cli_graph:coverage(maps:get(<<"result">>,ba_cli:request(Name,
        #{<<"method">> => <<"session_graph_watch">>,<<"interval_ms">> => 5000,<<"lease_ms">> => 10000})),Expect),
    Whole=complete(Graph),
    case Whole orelse erlang:monotonic_time(millisecond)>=Deadline of
        true -> ba_cli:emit(Graph),Whole orelse halt(1),ok;
        false -> receive after 1000 -> watch(Name,Expect,Deadline) end
    end.
graph_until(Collect,Until,Context,Started,Deadline,Round) ->
    Graph=Collect(),Checks=ba_cli_graph:checks(Until,Graph,Context),
    Satisfied=complete(Graph) andalso lists:all(fun(#{passed := P}) -> P end,Checks),
    Now=erlang:monotonic_time(millisecond),
    case Satisfied orelse Now>=Deadline of
        true ->
            ba_cli:emit(#{until => Until,satisfied => Satisfied,rounds => Round,seconds => (Now-Started)/1000,
                          checks => Checks,graph => Graph}),
            Satisfied orelse halt(1),ok;
        false -> receive after 1000 -> graph_until(Collect,Until,Context,Started,Deadline,Round+1) end
    end.

observers() -> [N || N <- ba_cli_store:names(),lists:prefix("ba-monitor-",N)].

choose(A,Root) ->
    case invitation(A,Root) of
        {Invitation,Body} ->
            Id=maps:get(<<"session">>,Body),Name="ba-monitor-"++binary_to_list(Id),
            ensure(Name,Invitation,Id,A,Root),remember(Invitation,A),Name;
        invalid ->
            case maps:get(no_user_state,A,false) of
                true -> fail(<<"With --no-user-state, supply --invitation-file or --devicename.">>);
                false -> ok
            end,
            case [N || N <- observers(),live_observer(N)] of
                [N] -> io:put_chars(standard_error,"Using existing authorized observer; no new invitation is required.\n"),N;
                [] -> fail(<<"No active observer or valid saved invitation. Supply a fresh --invitation-file. No Session was created.">>);
                _ -> fail(<<"Several observers are active. Select one with --devicename or a valid --invitation-file.">>)
            end
    end.
invitation(A,Root) ->
    Data=case A of
        #{invitation_file := Path} -> file:read_file(Path);
        #{no_user_state := true} -> invalid;
        _ -> case ba_cli_store:last_session() of
            {ok,_}=Saved -> Saved;
            _ -> file:read_file(filename:join([Root,"builds/CLI/private/monitor-invitation.txt"]))
        end
    end,
    case Data of
        {ok,B} -> Link=string:trim(B),try {_,I}=ba_invitation:parse_invitation(Link),{Link,I} catch _:_ -> invalid end;
        _ -> invalid
    end.
remember(_,#{no_user_state := true}) -> ok;
remember(Link,_) ->
    case ba_cli_store:remember_session(Link) of
        ok -> ok;
        _ -> io:put_chars(standard_error,"Could not save the monitor's last Session.\n")
    end.
remember_local(_,#{no_user_state := true}) -> ok;
remember_local(Name,A) ->
    try ba_cli:request(Name,#{<<"method">> => <<"invitation">>}) of
        #{<<"result">> := Link} when is_binary(Link) -> remember(Link,A);
        _ -> ok
    catch throw:{cli_error,_,_} -> ok end.
live_observer(Name) ->
    try
        R=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
        maps:get(<<"observer">>,maps:get(<<"managed">>,R),false) andalso
        maps:get(<<"state">>,maps:get(<<"session">>,R))=:=<<"authorized">>
    catch _:_ -> false end.

ensure(Name,Link,Id,A,Root) ->
    case ba_cli_store:read(Name) of
        {error,not_running} ->
            ba_cli:new_device(#{devicename => Name,enable => "",createsession => false,
                observer => true,relay_only => maps:get(relay_only,A,false),timeout => maps:get(timeout,A,"120s")},Root);
        {ok,_} -> ok;
        _ -> fail(<<"Monitor process record is unavailable; inspect its private runtime.log.">>)
    end,
    %% The Device has already recovered its saved Session. The selected
    %% invitation is needed for an idle observer's first join.
    R=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
    case maps:get(<<"observer">>,maps:get(<<"managed">>,R),false) of
        true -> ok;
        false -> fail(<<"Reserved monitor name is owned by a non-observer Device.">>)
    end,
    case maps:get(<<"session">>,R) of
        #{<<"state">> := <<"idle">>} -> ba_cli:request(Name,#{<<"method">> => <<"join_session">>,<<"invitation">> => Link});
        #{<<"session">> := Id} -> ok;
        _ -> fail(<<"Monitor belongs to another live Session. Stop it before changing invitations.">>)
    end,
    await_admission(Name,erlang:monotonic_time(millisecond)+ba_cli:timeout(A),undefined).
await_admission(Name,Until,LastState) ->
    Reply=ba_cli:request(Name,#{<<"method">> => <<"readiness">>}),
    View=maps:get(<<"result">>,Reply),State=maps:get(<<"membership_state">>,View),
    case maps:get(<<"admitted">>,View) of
        true -> ok;
        false ->
            case State of
                <<"idle">> -> fail(<<"The saved Session is no longer active. Supply a valid invitation from the current Session (--invitation-file PATH).">>);
                <<"revoked">> -> fail(<<"Admission was denied. Check revocation and that the Owner is online.">>);
                <<"ended">> -> fail(<<"The saved Session ended. A new Session needs a valid invitation.">>);
                _ -> ok
            end,
            case State=:=LastState of
                true -> ok;
                false -> io:format(standard_error,"Waiting for admission (~ts); checking the Session for the saved invitation...~n",[ba_cli_monitor_view:safe(State)])
            end,
            case erlang:monotonic_time(millisecond)>=Until of
                true -> fail(<<"Timed out joining the saved Session. Keep its Owner online or supply a fresh invitation from the current Session.">>);
                false -> receive after 250 -> ok end,await_admission(Name,Until,State)
            end
    end.

loop(Name,A,Names) ->
    Timing=#{<<"peer_limit">> => 16,<<"die_off_ms">> => 1000,<<"t_max_ms">> => 5000},
    Once=maps:get(once,A,false),
    {Next,NextNames}=try session_frames(Name,Timing,maps:get(metrics,A,false),Names) of
        Frames ->
            {Rated,Rates}=refresh_rates(Frames,maps:get(rates,A,#{}),erlang:monotonic_time(millisecond)),
            show(Rated,A),
            {A#{rates => Rates},device_names(Frames)}
    catch throw:{cli_error,_,Detail} when not Once ->
        io:put_chars(["Device read failed, retrying: ",ba_cli_monitor_view:safe(error_text(Detail)),"\n"]),
        {A,Names}
    end,
    case Once of
        true -> ok;
        false -> receive stop_monitor -> ok after maps:get(interval,A,5000) -> loop(Name,Next,NextNames) end
    end.

device_names(Frames) ->
    maps:from_list([{Id,N} || Frame <- Frames,
        #{<<"id">> := Id,<<"name">> := N} <- maps:get(<<"devices">>,Frame),N=/=<<>>]).

%% Count all new receipts between terminal refreshes, including bursts that
%% finished before this look. Use elapsed time rather than assuming exactly 1 s.
refresh_rates(Frames,Previous,Now) ->
    lists:mapfoldl(fun(Frame,Acc) ->
        Key={maps:get(<<"device">>,Frame,undefined),maps:get(<<"session">>,maps:get(<<"session">>,Frame,#{}),undefined)},
        case maps:find(<<"gossip_stats">>,Frame) of
            {ok,#{<<"received">> := Total}=Stats} ->
                Next=case maps:find(Key,Previous) of
                    {ok,{Old,At}} when Now>At,Total>=Old ->
                        Frame#{<<"gossip_stats">> := Stats#{<<"per_second">> => round((Total-Old)*1000/(Now-At)),
                            <<"since_refresh">> => Total-Old,<<"refresh_ms">> => Now-At}};
                    _ -> Frame
                end,
                {Next,Acc#{Key => {Total,Now}}};
            _ -> {Frame,Acc}
        end
    end,#{},Frames).

print_once(Name,Timing0) ->
    {Select,Timing}=case maps:take(select,Timing0) of {Re,T} -> {Re,T};error -> {undefined,Timing0} end,
    Frames=[selected_frame(Select,F) || F <- session_frames(Name,Timing,false,#{})],
    ba_cli_monitor_view:print(Frames).

selected_frame(undefined,Frame) -> Frame;
selected_frame(Re,#{<<"devices">> := Rows}=Frame) ->
    Frame#{<<"devices">> := [R || R <- Rows,ba_cli:selected(Re,maps:get(<<"name">>,R,<<>>))]};
selected_frame(_,Frame) -> Frame.

session_frames(Name,Timing,Metrics,Names) ->
    Reply=ba_cli:request(Name,#{<<"method">> => <<"list_sessions">>}),
    Tabs=[Tab || #{<<"session">> := Id}=Tab <- maps:get(<<"sessions">>,Reply,[]),is_binary(Id)],
    Command=Timing#{<<"method">> => <<"monitor">>,<<"levels">> => true,<<"metrics">> => Metrics,<<"full_graph">> => true},
    case Tabs of
        [] -> [frame_result(Name,Command,ba_cli:request(Name,Command),Names)];
        _ -> [session_frame(Name,Tab,Command,Names) || Tab <- Tabs]
    end.
session_frame(Name,#{<<"id">> := Scope}=Tab,Command,Names) ->
    Scoped=Command#{<<"session">> => Scope},
    try ba_cli:request(Name,Scoped) of
        #{<<"result">> := _}=Reply -> frame_result(Name,Scoped,Reply,Names);
        #{<<"error">> := Error} -> unavailable_session(Tab,Error)
    catch throw:{cli_error,_,Detail} -> unavailable_session(Tab,error_text(Detail)) end.
unavailable_session(Tab,Error) ->
    #{<<"session">> => maps:with([<<"session">>,<<"name">>],Tab),<<"state">> => <<"unavailable">>,
      <<"error">> => Error,<<"devices">> => []}.
frame_result(Name,Command,#{<<"result">> := Raw},Names) ->
    Rows=[case maps:get(<<"name">>,Row,maps:get(maps:get(<<"id">>,Row),Names,<<>>)) of
        <<>> -> Row;N -> Row#{<<"name">> => N}
    end || Row <- maps:get(<<"devices">>,Raw)],
    Frame=Raw#{<<"devices">> := Rows,<<"recent_gossip">> => maps:get(<<"recent_gossip">>,Raw,null)},
    monitor_fields(Name,Command,Frame);
frame_result(_,_,#{<<"error">> := Error},_) -> fail(Error).

monitor_fields(_,_,#{<<"graph_stats">> := _}=Frame) -> Frame;
monitor_fields(Name,Command,#{<<"state">> := <<"authorized">>}=Frame) ->
    %% Older Inspectors can supply their local graph.
    GraphRequest=(maps:with([<<"session">>],Command))#{<<"method">> => <<"connection_graph">>},
    Frame#{<<"graph_stats">> => read_graph_stats(Name,GraphRequest)};
monitor_fields(_,_,Frame) -> Frame.

read_graph_stats(Name,Command) ->
    try ba_cli:request(Name,Command) of
        #{<<"result">> := #{<<"stats">> := Stats}} -> Stats;
        #{<<"result">> := Graph} ->
            json:decode(iolist_to_binary(json:encode(ba_connection_map:statistics(Graph))));
        _ -> null
    catch throw:{cli_error,_,_} -> null;error:_ -> null end.

error_text(#{error := E}) when is_binary(E) -> E;
error_text(#{error := E}) -> iolist_to_binary(io_lib:format("~p",[E]));
error_text(_) -> <<"unknown error">>.
show(Frames,A) ->
    Path=maps:get(snapshot_path,A),
    Snapshot=#{<<"sessions">> => Frames},
    Saved=case ba_cli_store:replace(Path,Snapshot) of
        ok -> Path;
        {error,Reason} -> io:format(standard_error,"Could not save monitor snapshot: ~p~n",[Reason]),undefined
    end,
    case maps:get(json,A,false) of
        true ->
            [First|_]=Frames,
            %% Keep the first Session at its existing location for CLI consumers.
            Data=case Frames of [_] -> First;_ -> maps:merge(First,Snapshot) end,
            io:put_chars([json:encode(Data),$\n]);
        false -> ba_cli_monitor_view:print(Frames,Saved,maps:get(details,A,false))
    end.

render(Data) -> ba_cli_monitor_view:render(Data,false).
render(Data,Color) -> ba_cli_monitor_view:render(Data,Color).

fail(Text) -> throw({cli_error,1,#{error => Text}}).
