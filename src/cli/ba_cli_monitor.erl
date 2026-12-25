%% Console projection of ordinary Session-member observations. No PCM or audio I/O.
-module(ba_cli_monitor).
-export([run/2,print_once/2,render/1,render/2,streams/1]).
-ifdef(TEST).
-export([refresh_rates/3]).
-endif.
run(#{createsession := true}=A,Root) -> ba_cli:emit(create(A,Root));
run(#{streams := true}=A,Root) ->
    Name=case maps:find(devicename,A) of {ok,N} -> N;error -> choose(A,Root) end,
    Ms=ba_cli:timeout(#{timeout => maps:get(wait,A,"10s")}),
    Ms=<ba_quiescence:max_ms() orelse fail(<<"Stream collection wait must be at most 120s.">>),
    #{<<"result">> := Graph}=ba_cli:request(Name,
        #{<<"method">> => <<"session_connection_graph">>,<<"t_max_ms">> => Ms}),
    ba_cli:emit(streams(Graph));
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
    follow_chat(Name,filename:join([Root,"builds/live/chat.log"])),
    loop(Name,A#{snapshot_path => ba_cli_store:monitor_snapshot_path(Name)},maps:get(metrics,A,false),#{}).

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
    case [N || N <- ba_cli_store:names(),lists:prefix("ba-monitor-",N)] of
        [] -> ok;
        Running -> fail(iolist_to_binary(["A Monitor is already running (",lists:join(", ",Running),"). Stop it first."]))
    end,
    Name="ba-monitor-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(4))),
    _=ba_cli:new_device((maps:with([reception,timeout,relay_only],A))#{devicename => Name,createsession => true,enable => "",
        until => "admitted"},Root),
    R=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
    #{device => list_to_binary(Name),session => maps:get(<<"session">>,maps:get(<<"session">>,R))}.
%% Every Device's published state, gathered by gossip and merged; one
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
            Ms=ba_cli:timeout(#{timeout => maps:get(wait,A,"10s")}),
            Ms=<ba_quiescence:max_ms() orelse fail(<<"Graph collection wait must be at most 120s.">>),
            Graph=ba_cli_graph:coverage(maps:get(<<"result">>,ba_cli:request(Name,
                #{<<"method">> => <<"session_connection_graph">>,<<"t_max_ms">> => Ms})),Expect),
            ba_cli:emit(Graph),
            Expect=:=undefined orelse complete(Graph) orelse halt(1);
        {ok,Until} ->
            Snapshot=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
            Search=maps:get(<<"neighbour_search">>,maps:get(<<"session">>,Snapshot),#{}),
            Context=#{monitor => maps:get(<<"device">>,Snapshot),expect => maps:get(expect,A,undefined),
                      target => maps:get(<<"target">>,Search,ba_neighbours:default_target())},
            Started=erlang:monotonic_time(millisecond),
            graph_until(Collect,Until,Context,Started,Started+ba_cli:timeout(#{timeout => maps:get(wait,A,"120s")}),1)
    end.
%% A short lease, asked again each second, so the Devices stop soon after this ends.
complete(Graph) -> maps:get(<<"complete">>,maps:get(<<"coverage">>,Graph)).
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
%% Live tests: every chat entry the monitored Device sees is appended to a file
%% Claude can read while the owner tests. One line per entry, never rewritten.
follow_chat(Name,Path) ->
    ok=filelib:ensure_dir(Path),
    spawn_link(fun() -> chat_loop(Name,Path,sets:new([{version,2}])) end).
chat_loop(Name,Path,Seen) ->
    Next=try ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}) of
        R ->
            Names=maps:from_list([{maps:get(<<"id">>,D),maps:get(<<"name">>,D,<<>>)} || D <- maps:get(<<"devices">>,R,[])]),
            New=[M || M <- maps:get(<<"messages">>,R,[]),not sets:is_element(key(M),Seen)],
            case New of
                [] -> ok;
                _ -> ok=file:write_file(Path,[chat_line(M,Names) || M <- New],[append])
            end,
            lists:foldl(fun(M,Acc) -> sets:add_element(key(M),Acc) end,Seen,New)
    catch throw:{cli_error,_,_} -> Seen end,
    receive after 1000 -> chat_loop(Name,Path,Next) end.
key(M) -> {maps:get(<<"id">>,M),maps:get(<<"sender">>,M)}.
chat_line(M,Names) ->
    Time=calendar:system_time_to_rfc3339(maps:get(<<"time">>,M),[{unit,second},{offset,"Z"}]),
    Sender=maps:get(<<"sender">>,M),
    Who=case maps:get(Sender,Names,<<>>) of <<>> -> binary:part(Sender,0,min(12,byte_size(Sender)));N -> N end,
    [Time," ",Who,": ",maps:get(<<"text">>,M),"\n"].
choose(A,Root) ->
    Parsed=invitation(A,Root),
    case Parsed of
        {Invitation,Body} ->
            Id=maps:get(<<"session">>,Body),Name="ba-monitor-"++binary_to_list(Id),
            ensure(Name,Invitation,Id,A,Root),remember(Invitation,A),Name;
        invalid ->
            case maps:get(no_user_state,A,false) of
                true -> fail(<<"With --no-user-state, supply --invitation-file or --devicename.">>);
                false -> ok
            end,
            Candidates=case maps:find(devicename,A) of {ok,Selected} -> [Selected];error -> [Candidate || Candidate <- ba_cli_store:names(),lists:prefix("ba-monitor-",Candidate)] end,
            Live=[N || N <- Candidates,live_observer(N)],
            case Live of
                [N] -> io:put_chars(standard_error,"Using existing authorized observer; no new invitation is required.\n"),N;
                [] -> fail(<<"No active observer or valid saved invitation. Supply a fresh --invitation-file. No Session was created.">>);
                _ -> fail(<<"Several observers are active. Select one with --devicename or a valid --invitation-file.">>)
            end
    end.
invitation(A,Root) ->
    Saved=case maps:is_key(invitation_file,A) orelse maps:get(no_user_state,A,false) of
        true -> {error,not_selected};false -> ba_cli_store:last_session()
    end,
    Data=case Saved of
        {ok,_} -> Saved;
        _ -> case maps:get(no_user_state,A,false) andalso not maps:is_key(invitation_file,A) of
            true -> {error,not_selected};false -> file:read_file(invitation_path(A,Root))
        end
    end,
    case Data of
        {ok,B} -> Link=string:trim(B),try {_,I}=ba_invitation:parse_invitation(Link),{Link,I} catch _:_ -> invalid end;
        _ -> invalid
    end.
remember(Link,A) ->
    case maps:get(no_user_state,A,false) of
        true -> ok;
        false -> case ba_cli_store:remember_session(Link) of
            ok -> ok;_ -> io:put_chars(standard_error,"Could not save the monitor's last Session.\n")
        end
    end.
remember_local(Name,A) ->
    case maps:get(no_user_state,A,false) of
        true -> ok;
        false -> try ba_cli:request(Name,#{<<"method">> => <<"invitation">>}) of
            #{<<"result">> := Link} when is_binary(Link) -> remember(Link,A);
            _ -> ok
        catch throw:{cli_error,_,_} -> ok end
    end.
live_observer(Name) ->
    try
        R=ba_cli:request(Name,#{<<"method">> => <<"snapshot">>}),
        maps:get(<<"observer">>,maps:get(<<"managed">>,R),false) andalso
        maps:get(<<"state">>,maps:get(<<"session">>,R))=:=<<"authorized">>
    catch _:_ -> false end.

invitation_path(A,Root) -> maps:get(invitation_file,A,filename:join([Root,"builds/CLI/private/monitor-invitation.txt"])).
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
                false -> io:format(standard_error,"Waiting for admission (~ts); checking the Session for the saved invitation...~n",[safe(State)])
            end,
            case erlang:monotonic_time(millisecond)>=Until of
                true -> fail(<<"Timed out joining the saved Session. Keep its Owner online or supply a fresh invitation from the current Session.">>);
                false -> receive after 250 -> ok end,await_admission(Name,Until,State)
            end
    end.

loop(Name,A,Metrics,Names) ->
    try session_frames(Name,#{<<"peer_limit">> => 16,<<"die_off_ms">> => 1000,<<"t_max_ms">> => 5000},Metrics,Names) of
        Frames -> Now=erlang:monotonic_time(millisecond),
                  {Rated,Rates}=refresh_rates(Frames,maps:get(rates,A,#{}),Now),
                  show(Rated,Name,A#{rates => Rates})
    catch throw:{cli_error,_,Detail} when not (is_map_key(once,A) andalso map_get(once,A) =:= true) ->
        io:put_chars(["Device read failed, retrying: ",safe(error_text(Detail)),"\n"]),
        receive stop_monitor -> ok after maps:get(interval,A,5000) -> loop(Name,A,Metrics,Names) end
    end.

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
    io:put_chars(render_frames(Frames,terminal_color(),false)).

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
show(Frames,Name,A) ->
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
        false ->
            case terminal_columns() of {ok,_} -> io:put_chars(<<27,"[H",27,"[2J">>);_ -> ok end,
            io:put_chars(render_sessions(Frames,terminal_color(),Saved,maps:get(details,A,false)))
    end,
    case maps:get(once,A,false) of
        true -> ok;
        false ->
            NextNames=maps:from_list([{Id,N} || Frame <- Frames,
                #{<<"id">> := Id,<<"name">> := N} <- maps:get(<<"devices">>,Frame),N=/=<<>>]),
            receive stop_monitor -> ok after maps:get(interval,A,5000) -> loop(Name,A,maps:get(metrics,A,false),NextNames) end
    end.
render(Data) -> render(Data,false).
render(Data,Color) -> render_sessions([Data],Color,undefined,false).
render_sessions(Frames,Color,Path,Details) ->
    Info=case Path of undefined -> [];_ -> ["more info: ",snapshot_link(Path),"\n"] end,
    ["BEAM-Audio Monitor running\n",Info,"\n",render_frames(Frames,Color,Details)].

render_frames(Frames,Color,Details) ->
    Width=case terminal_columns() of {ok,Cols} -> max(1,Cols-1);_ -> 120 end,
    Layout=device_layout(case Color of true -> max(1,Width-2);false -> Width end,Details),
    lists:join("\n",[render_session(Frame,Color,Width,Layout,Details) || Frame <- Frames]).

render_session(Data,Color,Width,Layout,Details) ->
    Session=maps:get(<<"session">>,Data),Rows=maps:get(<<"devices">>,Data),
    Name=case maps:get(<<"state">>,Data) of
        <<"idle">> -> "No joined Session";
        _ -> safe(maps:get(<<"name">>,Session,<<"Session">>))
    end,
    Policy=maps:get(<<"offset_policy">>,maps:get(<<"clock">>,Data,#{}),#{}),
    Response=case maps:get(<<"offset_ms">>,Policy,null) of
        Ms when is_integer(Ms) -> [integer_to_list(Ms)," ms",case maps:get(<<"ready">>,Policy,false) of true -> [];false -> " (not ready)" end];
        _ -> "N/A"
    end,
    Error=case maps:find(<<"error">>,Data) of {ok,E} -> ["  ! ",safe(E),"\n"];error -> [] end,
    CollectionErrors=[["  ! ",safe(K)," ",safe(E),"\n"] || K <- [<<"collection_error">>,<<"graph_error">>],
        E <- [maps:get(K,Data,null)],E=/=null],
    LocalRows=[row_lines(R,Color,Layout,Session,Details) || R <- Rows,maps:get(<<"local">>,R,false)],
    OtherRows=[row_lines(R,Color,Layout,Session,Details)
        || R <- lists:sublist([R || R <- Rows,not maps:get(<<"local">>,R,false)],16)],
    Spacer=case LocalRows of [] -> [];_ -> "\n" end,
    Rule=paint("90",lists:duplicate(Width,$-),Color),
    [paint("1",fit(Name,max(1,Width-45)),Color),"  Response time: ",Response,
     session_activity(Session,Color),"\n",Error,CollectionErrors,graph_lines(Data),
     case Color of true -> " ";false -> [] end,table_header(Layout,Color),"\n",Rule,"\n",
     LocalRows,Spacer,OtherRows,recent_lines(Data,Width,Color)].

graph_lines(#{<<"graph_scope">> := <<"session">>,<<"graph_stats">> := #{<<"neighbour_connections">> := Links,
        <<"stream_connections">> := Streams,<<"open_streams">> := Open,<<"held_streams">> := Held}=Stats,
        <<"graph_coverage">> := #{<<"reported">> := Reported,<<"missing">> := Missing}}=Data) ->
    ["Links ",integer_to_list(Links)," | Streams ",integer_to_list(Streams),
     " | Open ",integer_to_list(Open)," | Held ",integer_to_list(Held)," | Reports ",integer_to_list(Reported)," | Missing ",integer_to_list(length(Missing)),"\n",
     missing_lines(Data),
     path_lines(Stats),rating_lines(Stats),"\n",kind_lines(Stats)];
graph_lines(#{<<"graph_scope">> := <<"session">>,<<"graph_stats">> := null}) -> "Session graph unavailable\n";
graph_lines(#{<<"graph_stats">> := #{<<"neighbour_connections">> := Links,<<"observed_open_streams">> := Streams,
        <<"observed_held_streams">> := Held}=Stats}) ->
    ["Local graph  Links ",integer_to_list(Links)," | Open streams ",integer_to_list(Streams),
     " | Held ",integer_to_list(Held),"\n",path_lines(Stats),"\n"];
graph_lines(#{<<"state">> := <<"authorized">>,<<"graph_stats">> := null}) -> "Local graph unavailable\n";
graph_lines(_) -> [].

missing_lines(#{<<"graph">> := Graph}) ->
    Label=fun(Id) -> safe(maps:get(Id,maps:get(<<"names">>,Graph,#{}),binary:part(Id,0,min(8,byte_size(Id))))) end,
    Age=fun(null) -> "never"; (S) -> [integer_to_list(S)," s ago"] end,
    [["No report  ",Label(Id),": connection heard ",Age(C),", messages ",Age(M),"\n"]
      || {Id,#{<<"connection_s">> := C,<<"messages_s">> := M}} <- lists:sort(maps:to_list(maps:get(<<"silent">>,maps:get(<<"coverage">>,Graph,#{}),#{})))];
missing_lines(_) -> [].

%% How many Devices rate poor, and how many were rated at all.
rating_lines(#{<<"ratings">> := Ratings}) when map_size(Ratings)>0 ->
    Count=fun(Kind,Worst) ->
        Counts=maps:get(Kind,Ratings,#{}),
        [integer_to_list(maps:get(Worst,Counts,0)),"/",integer_to_list(lists:sum(maps:values(Counts)))] end,
    [" | Slow ",Count(<<"delay">>,<<"slow">>)," | Busy ",Count(<<"availability">>,<<"busy">>)];
rating_lines(_) -> [].

%% The five topic families with the most gossip bytes, with what happened to them.
kind_lines(#{<<"gossip_kinds">> := Kinds}) ->
    Size=fun(Actions) -> lists:sum([B || [_,B] <- maps:values(Actions)]) end,
    Top=lists:sublist(lists:reverse(lists:sort([{Size(A),F,A} || {F,A} <- maps:to_list(Kinds)])),5),
    Keys=[<<"duplicate">>,<<"forwarded">>,<<"greeting">>,<<"published">>,<<"received">>],
    Row=fun(Topic,Bytes,Cells) ->
        [pad(Topic,16),string:pad(Bytes,11,leading),
         [[" ",string:pad(C,8,leading)] || C <- Cells],"\n"] end,
    Count=fun(A,K) -> case maps:find(K,A) of {ok,[N,_]} -> integer_to_list(N); error -> "-" end end,
    case Top of
        [] -> [];
        _ -> [Row("Gossip","Bytes",["Dup","Fwd","Greeting","Pub","Recv"]),
              [begin
                   Extra=maps:without(Keys,A),
                   Cells=case map_size(Extra) of
                       0 -> [Count(A,K) || K <- Keys];
                       _ -> [lists:join(" ",[[K,"=",integer_to_list(N)] || {K,[N,_]} <- lists:sort(maps:to_list(A))])]
                   end,
                   Row(safe(F),integer_to_list(Bytes),Cells)
               end || {Bytes,F,A} <- Top]]
    end;
kind_lines(_) -> [].

path_lines(Stats) ->
    ["Path nodes  Neighbours ",path_range(maps:get(<<"neighbour_path_nodes">>,Stats,null)),
     " | Active streams ",path_range(maps:get(<<"active_stream_path_nodes">>,Stats,null))].

path_range(#{<<"min">> := Min,<<"max">> := Max}) ->
    [integer_to_list(Min),"-",integer_to_list(Max)];
path_range(_) -> "-".

recent_lines(#{<<"recent_gossip">> := Messages}=Data,Width,Color) when is_list(Messages) ->
    Recent=lists:nthtail(max(0,length(Messages)-4),Messages),
    ["\n",gossip_stats_line(Data,Width),lists:duplicate(4-length(Recent),$\n),
     [[case Text of <<"! ",_/binary>> -> paint("31",fit(safe(Text),Width),Color); _ -> fit(safe(Text),Width) end,"\n"] || Text <- Recent]];
recent_lines(#{<<"state">> := <<"authorized">>,<<"recent_gossip">> := null},Width,_) ->
    ["\n",fit("Gossip unavailable. Restart this Device to load the updated runtime.",Width),"\n"];
recent_lines(_,_,_) -> [].

gossip_stats_line(#{<<"gossip_stats">> := #{<<"received">> := Total,<<"last_second">> := Recent,
                                           <<"rejected">> := Rejected}=Stats}=Data,Width) ->
    Rate=case maps:find(<<"per_second">>,Stats) of
        {ok,N} -> io_lib:format("~B/s",[N]);
        error -> io_lib:format("~B in last 1 s",[Recent])
    end,
    Traffic=case maps:get(<<"gossip_transport">>,Data,null) of
        #{<<"sent">> := Sent,<<"received">> := Received} -> io_lib:format(" | sent ~B recv ~B",[Sent,Received]);
        _ -> []
    end,
    Text=lists:flatten([io_lib:format("Gossip  ~B unique | ~s | ~B rejected",[Total,Rate,Rejected]),Traffic]),
    [fit(Text,Width),"\n"];
gossip_stats_line(_,_) -> [].

session_activity(#{<<"activity">> := <<"on_air">>},Color) -> ["  ",paint("31","On air",Color)];
session_activity(#{<<"activity">> := <<"quiet">>},Color) -> ["  ",paint("90","Quiet",Color)];
session_activity(#{<<"activity">> := <<"empty">>},Color) -> ["  ",paint("90","Empty",Color)];
session_activity(_,_) -> [].

snapshot_link(Path) ->
    case terminal_columns() of
        {ok,_} ->
            case os:getenv("TERM_PROGRAM") of
                "vscode" -> hyperlink(Path);
                "iTerm.app" -> hyperlink(Path);
                %% Apple Terminal and other terminals can open the URL itself.
                _ -> file_url(Path)
            end;
        _ -> safe(Path)
    end.
hyperlink(Path) ->
    [<<27,"]8;;">>,file_url(Path),<<27,92>>,safe(filename:basename(Path)),<<27,"]8;;",27,92>>].
file_url(Path) ->
    Encoded=uri_string:quote(unicode:characters_to_binary(Path),"/:"),
    case Encoded of
        <<"/",_/binary>> -> <<"file://",Encoded/binary>>;
        _ -> <<"file:///",Encoded/binary>>
    end.

%% One aligned line per Device. Only errors add lines.
row_lines(#{<<"id">> := Id,<<"state">> := State}=R,Color,Layout,Session,Details) ->
    Caps=maps:get(<<"capabilities">>,R,#{}),
    Audio=maps:get(<<"audio">>,Caps,#{}),
    {Name,_Instance}=device_label(maps:get(<<"name">>,R,<<>>)),
    Marks=privilege_marks(row_privileges(R,Session)),
    Status={device_status(State),State},
    IdText=case Details of true -> ["ID: ",short_id(Id)];false -> short_id(Id) end,
    Value=device_values({Name,Marks},Status,IdText,Audio,R,Color,Layout),
    Active=lists:any(fun(K) -> maps:get(<<"state">>,maps:get(K,Audio,#{}),none)=:= <<"running">> end,
                     [<<"broadcast">>,<<"microphone">>]),
    Line=case {Color,Active} of
        {true,true} ->
            Raw=device_values({Name,Marks},Status,IdText,Audio,R,false,Layout),
            Rule=lists:duplicate(text_width(Raw),16#2500),
            [paint("31",[16#250C,Rule,16#2510],true),"\n",paint("31",[16#2502],true),Value,
             paint("31",[16#2502],true),"\n",paint("31",[16#2514,Rule,16#2518],true),"\n"];
        {true,false} -> [" ",Value,"\n"];
        _ -> [Value,"\n"]
    end,
    [Line,
     diagnostic_lines(Caps,Audio,Color)].

row_privileges(#{<<"privileges">> := Held},_) -> Held;
%% Older Device snapshots only show the local privileges and grant holders.
row_privileges(#{<<"local">> := true},Session) -> maps:get(<<"privileges">>,Session,[]);
row_privileges(#{<<"id">> := Id},Session) ->
    [<<"grant">> || lists:member(Id,maps:get(<<"grant_holders">>,Session,[]))].

privilege_marks(Held) ->
    case [Mark || {Privilege,Mark} <- [{grant,$+},{on_air,$♪},{ban,$⊘}],ba_privileges:has(Privilege,Held)] of
        [] -> [];
        Marks -> [$ |Marks]
    end.

%% Headings and values use the same widths at each terminal size.
device_layout(Width,_) when Width<48 -> {name_only,Width};
device_layout(Width,Details) ->
    {Gap,StatusWidth,IdWidth,MicWidth,SpeakerWidth,AirWidth,SpeakerLabel}=case Width of
        W when W>=104 -> {2,13,case Details of true -> 16;false -> 12 end,9,11,8,"Speaker"};
        W when W>=57 -> {1,10,8,7,7,7,"Speaker"};
        _ -> {1,7,8,7,7,7,"Spk"}
    end,
    FieldsWidth=5*Gap+StatusWidth+IdWidth+MicWidth+SpeakerWidth+AirWidth,
    NameLimit=case Details of true -> max(10,Width-FieldsWidth-16);false -> 30 end,
    Available=Width-FieldsWidth,
    DelayWidth=case Available>=12+Gap+7 of true -> 7;false -> 0 end,
    Reserved=case DelayWidth of 0 -> 0;_ -> Gap+DelayWidth end,
    %% The output's volume knob and the level after it, where the name still fits.
    Knob=2*Gap+5+7,
    Knobs=Available-Reserved-Knob>=16,
    NameWidth=min(NameLimit,Available-Reserved-case Knobs of true -> Knob;false -> 0 end),
    #{knobs => Knobs,widths => [NameWidth,StatusWidth,IdWidth,MicWidth,SpeakerWidth,AirWidth],
      gap => lists:duplicate(Gap,$ ),speaker => SpeakerLabel,delay => DelayWidth}.

table_header({name_only,Width},Color) -> paint("90",fit("Device",Width),Color);
table_header(#{widths := [Name,Status,Id,Mic,Speaker,Air],gap := Space,speaker := SpeakerLabel,delay := Delay,knobs := Knobs},Color) ->
    Columns=[pad("Device",Name),pad("Status",Status),pad("ID",Id),pad("Mic",Mic),pad(SpeakerLabel,Speaker)]
        ++[pad(Text,W) || {Text,W} <- [{"Vol",5},{"Output",7}],Knobs],
    Last=case Delay>=5 of true -> [pad("On air",Air),Space,"Delay"];false -> fit("On air",Air) end,
    paint("90",lists:join(Space,Columns++[Last]),Color).

device_values(Name,_,_,_,_,Color,{name_only,Width}) ->
    name_cell(Name,Width,Color);
device_values(Name,Status,Id,Audio,Row,Color,
              #{widths := [NameWidth,StatusWidth,IdWidth,MicWidth,SpeakerWidth,AirWidth],
                gap := Space,delay := DelayWidth,knobs := Knobs}) ->
    Mic=channel(maps:get(<<"microphone">>,Audio,#{}),"live",MicWidth),
    %% As in the app: red is sound everyone gets (Mic, On air), green sound this
    %% Device gets, grey no activity: a ready speaker, or one playing silence (-96 dB).
    Output=maps:get(<<"speaker">>,Audio,#{}),
    Speaker=case channel(Output,"playing",SpeakerWidth) of
        {Level,<<"running">>} ->
            Silent=case Output of #{<<"peak_db">> := Peak} when is_number(Peak) -> Peak=< -95.5;_ -> false end,
            {Level,case Silent of true -> <<"ready">>;false -> <<"playing">> end};
        Other -> Other
    end,
    Broadcast=maps:get(<<"broadcast">>,Audio,#{}),
    {Air,AirState}=on_air(Broadcast),
    AirText=fit(meter_text(Air,Broadcast,AirWidth),AirWidth),
    Head=[name_cell(Name,NameWidth,Color),Space,control_cell(Status,StatusWidth,Color),Space,
          paint("90",pad(Id,IdWidth),Color),Space,control_cell(Mic,MicWidth,Color),
          Space,control_cell(Speaker,SpeakerWidth,Color),Space,
          [[pad(Text,W),Space] || {Text,W} <- [{volume_text(Output),5},{output_text(Output),7}],Knobs],
          tint(AirState,AirText,Color)],
    case DelayWidth of
        0 -> Head;
        _ -> [Head,lists:duplicate(AirWidth-text_width(AirText),$ ),Space,fit(delay_text(Row),DelayWidth)]
    end.

%% The OS applies its volume after the Speaker level: Output is the level with
%% it. An OS that does not tell decibels (iOS) leaves it unknown.
volume_text(#{<<"muted">> := 1}) -> "muted";
volume_text(#{<<"volume_pct">> := Percent}) when is_integer(Percent) -> integer_to_list(Percent)++"%";
volume_text(_) -> "-".
output_text(#{<<"muted">> := 1}) -> "muted";
output_text(#{<<"peak_db">> := Peak,<<"volume_cdb">> := Gain}=Meter) when is_number(Peak),is_number(Gain) ->
    meter_text("",Meter#{<<"peak_db">> := max(-96,Peak+Gain/100)},7);
output_text(#{<<"volume_pct">> := _}) -> "unknown";
output_text(_) -> "-".

%% Keep the last reading visible while the report is still retained. A tilde
%% marks one older than the window Automatic uses.
delay_text(#{<<"reported_delay_ms">> := Ms}=Row) when is_integer(Ms) ->
    Prefix=case maps:get(<<"reported_delay_age_ms">>,Row,0)>7000 of true -> "~";false -> [] end,
    Unit=case Prefix=/=[] andalso Ms>=1000 of true -> "ms";false -> " ms" end,
    [Prefix,integer_to_list(Ms),Unit];
delay_text(_) -> "-".

name_cell({Name,Marks},Width,Color) ->
    case Width-text_width(Marks) of
        Left when Left>0 ->
            Label=fit(Name,Left),
            [paint("1",Label,Color),[colored_mark(M,Color) || M <- Marks],lists:duplicate(Left-text_width(Label),$ )];
        _ -> paint("1",pad(Name,Width),Color)
    end.

colored_mark($+,Color) -> paint("33","+",Color);
colored_mark($♪,Color) -> paint("36",<<"♪"/utf8>>,Color);
colored_mark($⊘,Color) -> paint("35",<<"⊘"/utf8>>,Color);
colored_mark($ ,_) -> " ".

control_cell({Text,State},Width,Color) -> tint(State,pad(Text,Width),Color).
pad(Text,Width) ->
    Fitted=fit(Text,Width),
    [Fitted,lists:duplicate(Width-text_width(Fitted),$ )].

device_status(<<"ok">>) -> "Connected";
device_status(<<"timeout">>) -> "Timed out";
device_status(<<"observed">>) -> "Observed";
device_status(<<"reported">>) -> "Reported";
device_status(<<"idle">>) -> "Not connected";
device_status(State) -> safe(State).

%% More packets arriving late than played: say so, not just a silent meter.
channel(#{<<"late">> := true},_,_) -> {"LATE",<<"error">>};
channel(Entry,Running,Width) ->
    State=maps:get(<<"state">>,Entry,<<"unknown">>),
    Status=case State of
        <<"running">> -> Running;
        <<"disabled">> -> "off";
        <<"unsupported">> -> "n/a";
        <<"unknown">> -> "-";
        _ -> safe(State)
    end,
    {meter_text(Status,Entry,Width),State}.

meter_text(Status,#{<<"peak_db">> := Peak,<<"meter_age_ms">> := Age},Width)
        when is_number(Peak),is_integer(Age),Age=<125000 ->
    Prefix=case Age>5000 of true -> "~";false -> [] end,
    Level=Prefix++integer_to_list(round(Peak))++"dB",
    WithStatus=Status++" "++Level,
    case text_width(WithStatus)=<Width of
        true -> WithStatus;
        false ->
            case text_width(Level)=<Width of true -> Level;false -> Status end
    end;
meter_text(Status,_,_) -> Status.
on_air(Entry) ->
    case maps:get(<<"state">>,Entry,<<"unknown">>) of
        <<"running">> -> {"ON AIR",<<"running">>};
        <<"unknown">> -> {"Air -",<<"unknown">>};
        <<"observed">> -> {"Air -",<<"unknown">>};
        <<"error">> -> {"Air err",<<"error">>};
        _ -> {"OFF AIR",<<"disabled">>}
    end.
%% Use OTP's terminal character widths for padding, and truncate
%% between graphemes so accents and emoji stay intact.
text_width(Text) ->
    lists:sum([cell_width(C) || C <- unicode:characters_to_list(Text)]).
cell_width(C) when C<128 -> 1;
cell_width(C) ->
    try prim_tty:npwcwidth(C) of
        %% OTP reports 0 for some visible characters (the apostrophe in "Paavo’s"):
        %% only a mark that joins the character before it takes no cell.
        0 -> case string:length([$a,C]) of 1 -> 0;_ -> 1 end;
        N when is_integer(N),N>0 -> N;
        _ -> 2
    catch error:_ -> 2 end.
fit(Text,Width) ->
    case text_width(Text)=<Width of
        true -> Text;
        false when Width=<3 -> lists:duplicate(Width,$.);
        false -> [fit_prefix(string:to_graphemes(Text),Width-3),"..."]
    end.
fit_prefix([],_) -> [];
fit_prefix([G|Rest],Left) ->
    Width=case is_integer(G) of true -> cell_width(G);false -> text_width(G) end,
    case Width=<Left of true -> [G|fit_prefix(Rest,Left-Width)];false -> [] end.

diagnostic_lines(Caps,Audio,Color) ->
    Channels=[{<<"microphone">>,"Mic"},{<<"speaker">>,"Speaker"},{<<"broadcast">>,"On air"}],
    Errors=[tint(<<"error">>,["  ! ",Label,": ",safe(Error),"\n"],Color) ||
        {Key,Label} <- Channels,Entry <- [maps:get(Key,Audio,#{})],
        Error <- [maps:get(<<"error">>,Entry,<<>>)],Error=/=<<>>,maps:get(<<"state">>,Entry,undefined)=/=<<"unsupported">>],
    [Errors,failure_history_line(maps:get(<<"audio_diagnostics">>,Caps,#{}),maps:get(<<"audio_trace">>,Caps,#{}),Color)].
%% These totals outlive individual media attempts and describe history.
failure_history_line(D,Trace,Color) ->
    Failures=[io_lib:format("~ts: ~B",[safe(K),V]) ||
        {K,V} <- lists:sort(maps:to_list(D)),is_integer(V),V>0,binary:match(K,<<".failure.">>)=/=nomatch],
    Recent=case lists:sort(fun(A,B) -> maps:get(<<"age_ms">>,A)<maps:get(<<"age_ms">>,B) end,maps:values(Trace)) of
        [E|_] -> [" (last ",safe(maps:get(<<"stage">>,E)),"/",safe(maps:get(<<"reason">>,E))," ",
                  number(maps:get(<<"age_ms">>,E) div 1000)," s ago)"];
        [] -> []
    end,
    case Failures of
        [] -> [];
        _ -> paint("90",["  Failure history: ",lists:join("  ",Failures),Recent,"\n"],Color)
    end.
short_id(Id) -> safe(binary:part(Id,0,min(12,byte_size(Id)))).

%% The app shows the given name first, then the model and Web label.
%% The second part of a runtime label may be an unshown hardware hostname.
device_label(<<>>) -> {"Device",<<>>};
device_label(Name) ->
    case binary:split(Name,<<" | ">>,[global]) of
        [Type,Second|Rest] ->
            {Given,Model}=case safe(Second) of
                [16#201C|Chars] when Chars=/=[] ->
                    case lists:reverse(Chars) of
                        [16#201D|Reversed] -> {lists:reverse(Reversed),Type};
                        _ -> {[],Type}
                    end;
                _ -> case string:prefix(Second,<<Type/binary," ">>) of
                    nomatch -> {[],Type};
                    _ -> {[],Second}
                end
            end,
            Parts=[Second|Rest],
            Web=[<<"Web">> || lists:member(<<"Web">>,Parts)],
            Last=lists:last(Parts),
            Instance=case byte_size(Last)>=6 andalso byte_size(Last)=<16 andalso ba_hex:valid(Last,byte_size(Last)) of
                true -> Last;
                false -> <<>>
            end,
            {lists:join(" ",[safe(P) || P <- [Given,Model]++Web,P=/=[]]),Instance};
        _ -> {safe(Name),<<>>}
    end.
terminal_color() ->
    os:getenv("NO_COLOR")=:=false andalso os:getenv("TERM")=/="dumb" andalso
        case terminal_columns() of {ok,_} -> true;_ -> false end.
terminal_columns() ->
    %% An inherited terminal can supply its size even while output is piped.
    case io:getopts() of
        Opts when is_list(Opts) ->
            case proplists:get_value(stdout,Opts,false) of
                true -> io:columns();
                false -> {error,enotsup}
            end;
        _ -> {error,enotsup}
    end.
tint(State,Text,Color) ->
    Code=case State of
        <<"playing">> -> "32";
        <<"running">> -> "31";
        <<"error">> -> "31";
        <<"ok">> -> "0";
        <<"disabled">> -> "90";
        <<"unsupported">> -> "90";
        <<"unknown">> -> "90";
        <<"ready">> -> "90";
        <<"unavailable">> -> "90";
        _ -> "33"
    end,paint(Code,Text,Color).
paint(Code,Text,true) -> [<<27,"[">>,Code,"m",Text,<<27,"[0m">>];
paint(_,Text,false) -> Text.
number(true) -> "running";
number(false) -> "stopped";
number(N) when is_integer(N) -> integer_to_list(N);
number(_) -> "N/A".
fail(Text) -> throw({cli_error,1,#{error => Text}}).

safe(Text) ->
    case unicode:characters_to_list(Text) of
        Chars when is_list(Chars) -> [case C>=32 andalso not (C>=127 andalso C<160) of true -> C;false -> $? end || C <- Chars];
        _ -> "?"
    end.
