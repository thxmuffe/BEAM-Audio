%% What happened in the Session lately, in a few kB: every Device summarizes its
%% own measurements (ba_device_summary) and this one puts them together. The
%% /ai assistant, the MCP server and `beamaudio report --summary` all use it.
%% Each Device's Inspect setting decides whether it answers.
-module(swarm_session_report).
-export([collect/1,ask/2,clocks/1]).
-ifdef(TEST).
-export([merge/4,parallel/2]).
-endif.
-define(MINUTES,15).
-define(MAX_MINUTES,120).
%% So many Devices are asked at once; the rest follow as answers come.
-define(PARALLEL,16).
-define(BUDGET_MS,60000).
%% Bounds of the answer, so that a large Session's report stays short too.
-define(DETAILED,16).
-define(LISTED,30).
-define(NOTE,<<"null means not measured: unknown, never zero or fine. Three numbers are [lowest, median, highest]. "
    "Playback comes from native counters and does not prove audible sound. Levels are before the volume knob, "
    "output_peak_db after it. Playback stops during a calibration round: then all Devices show callbacks_stalled "
    "and missing frames at once. Lists are cut to the worst or latest.">>).

%% R: minutes (up to 120), to_ms (default now) and device, an ID or its unique start.
collect(R) ->
    To=maps:get(<<"to_ms">>,R,erlang:system_time(millisecond)),
    Minutes=maps:get(<<"minutes">>,R,?MINUTES),Only=maps:get(<<"device">>,R,<<>>),
    case is_integer(Minutes) andalso Minutes>0 andalso Minutes=<?MAX_MINUTES andalso is_integer(To) andalso To>Minutes*60000 of
        true ->
            From=To-Minutes*60000,
            case ask(#{<<"read">> => <<"summary">>,<<"from_ms">> => From,<<"to_ms">> => To},Only) of
                {ok,Known,Answers} -> {ok,(merge(Answers,Known,From,To))#{session => swarm_session_scope:current()}};
                Error -> Error
            end;
        false -> {error,invalid_request}
    end.

%% How well each Device knows UTC, the clock everyone plays by. It says so
%% itself, from its latest reading: nothing is measured between two Devices.
clocks(R) ->
    case ask(#{<<"read">> => <<"state">>},maps:get(<<"device">>,R,<<>>)) of
        {ok,_,Answers} -> {ok,#{devices => [case A of
            {ok,#{<<"clock">> := Clock}} -> #{name => Name,id => Id,clock => Clock,error => null};
            {error,Reason} -> #{name => Name,id => Id,clock => null,error => Reason}
        end || {#{name := Name,id := Id},A} <- Answers]}};
        Error -> Error
    end.

%% Every Device of the Session, or the one whose ID starts with Only, answers
%% Read: {ok, Devices known, [{Device, Answer}]}.
ask(Read,Only) ->
    case is_binary(Only) andalso swarm_session_scope:current() of
        Session when is_binary(Session) ->
            Deadline=erlang:monotonic_time(millisecond)+?BUDGET_MS,
            case swarm:ask(devices,#{idle_ms => 2000,timeout_ms => 10000}) of
                {ok,Replies} ->
                    Known=[Row#{id => swarm:peer_id(Peer)} || {Peer,Row} <- Replies],
                    Start=string:uppercase(Only),
                    case [D || #{id := Id}=D <- Known,string:prefix(Id,Start)=/=nomatch] of
                        Asked when Only=:= <<>>;length(Asked)=:=1 ->
                            Ask=fun(Id) -> swarm_inspection:ask(Id,Read,Deadline-erlang:monotonic_time(millisecond)) end,
                            {ok,length(Known),parallel(Ask,Asked)};
                        _ -> {error,unknown_device}
                    end;
                Error -> Error
            end;
        _ -> {error,invalid_request}
    end.

parallel(Ask,Devices) -> parallel(Ask,Devices,#{},[]).
parallel(_,[],Running,Done) when map_size(Running)=:=0 -> lists:reverse(Done);
parallel(Ask,[#{id := Id}=D|Rest],Running,Done) when map_size(Running)<?PARALLEL ->
    Parent=self(),
    {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() ->
        Answer=try Ask(Id) catch _:_ -> {error,unavailable} end,
        Parent!{summary_answer,self(),Answer}
    end),
    parallel(Ask,Rest,Running#{Ref => {D,Pid}},Done);
parallel(Ask,Waiting,Running,Done) ->
    receive
        {summary_answer,Pid,Answer} ->
            case [{Ref,D} || {Ref,{D,P}} <- maps:to_list(Running),P=:=Pid] of
                [{Ref,D}] ->
                    unlink(Pid),erlang:demonitor(Ref,[flush]),
                    parallel(Ask,Waiting,maps:remove(Ref,Running),[{D,Answer}|Done]);
                [] -> parallel(Ask,Waiting,Running,Done)
            end;
        {'DOWN',Ref,process,_,_} when is_map_key(Ref,Running) ->
            {D,_}=maps:get(Ref,Running),
            parallel(Ask,Waiting,maps:remove(Ref,Running),[{D,{error,unavailable}}|Done])
    end.

merge(Answers,Known,From,To) ->
    Good=[{Name,Id,V} || {#{name := Name,id := Id},{ok,V}} <- Answers],
    Bad=[#{name => Name,id => Id,error => Reason} || {#{name := Name,id := Id},{error,Reason}} <- Answers],
    Rows=lists:sort(fun(A,B) -> trouble(A)>=trouble(B) end,Good),
    Faults=[F#{<<"device">> => Name} || {Name,_,#{<<"playback">> := #{<<"faults">> := L}}} <- Good,F <- L],
    Changes=[C#{<<"device">> => Name} || {Name,_,#{<<"changes">> := #{<<"latest">> := L}}} <- Good,C <- L],
    Worst=lists:sublist(lists:sort(fun(A,B) -> maps:get(<<"missing_frames">>,A)>=maps:get(<<"missing_frames">>,B) end,Faults),?LISTED),
    Latest=lists:sublist(lists:sort(fun(A,B) -> maps:get(<<"at_ms">>,A)>=maps:get(<<"at_ms">>,B) end,Changes),?LISTED),
    Count=fun(Part,Key) -> lists:sum([maps:get(Key,maps:get(Part,V)) || {_,_,V} <- Good,maps:get(Part,V)=/=null]) end,
    #{note => ?NOTE,from => clock(From),to => clock(To),devices_known => Known,devices_answered => length(Good),
      coverage => #{expected_devices => null,discovered_devices => Known,
                    devices_requested => length(Answers),devices_answered => length(Good),
                    note => <<"Discovery is partial. Answers do not establish full Session or history coverage.">>},
      not_answered => lists:sublist(Bad,?LISTED),not_answered_count => length(Bad),
      not_answered_left_out => max(0,length(Bad)-?LISTED),
      devices => [device(R,Known) || R <- lists:sublist(Rows,?DETAILED)],devices_left_out => max(0,length(Rows)-?DETAILED),
      faults => [times(F) || F <- lists:sort(fun(A,B) -> maps:get(<<"from_ms">>,A)=<maps:get(<<"from_ms">>,B) end,Worst)],
      faults_left_out => Count(<<"playback">>,<<"faults_count">>)-length(Worst),
      changes => [times(C) || C <- lists:reverse(Latest)],changes_left_out => Count(<<"changes">>,<<"count">>)-length(Latest)}.

%% Unknown playback first, then the most missing frames and changes.
trouble({_,_,#{<<"playback">> := null}}) -> {1,0,0};
trouble({_,_,#{<<"playback">> := #{<<"missing_frames">> := Missing},<<"changes">> := Changes}}) ->
    {0,case Missing of null -> 0;_ -> Missing end,case Changes of null -> 0;_ -> maps:get(<<"count">>,Changes) end}.

device({Name,Id,#{<<"playback">> := P,<<"changes">> := C,<<"levels">> := L,<<"join">> := J}=V},Known) ->
    V#{name => Name,id => Id,
       <<"playback">> := case P of null -> null;_ -> maps:remove(<<"faults">>,P) end,
       <<"changes">> := case C of null -> null;_ -> maps:get(<<"count">>,C) end,
       <<"levels">> := case L of null -> null;#{<<"queues">> := Q} -> L#{<<"queues">> := maps:map(fun(_,0) -> 0;(_,M) -> times(M) end,Q)} end,
       %% A small Session never reaches the usual target, so half_ms and full_ms can stay unknown.
       <<"join">> := case J of null -> null;_ -> (times(J))#{<<"most_possible">> => Known-1} end}.

%% Local time with its offset, so it can be compared with logs and what people saw.
times(Row) ->
    maps:fold(fun(Key,New,R) -> case maps:take(Key,R) of {Ms,Rest} -> Rest#{New => clock(Ms)};error -> R end end,Row,
              #{<<"from_ms">> => <<"from">>,<<"to_ms">> => <<"to">>,<<"at_ms">> => <<"at">>,<<"started_ms">> => <<"started">>}).
clock(Ms) -> list_to_binary(calendar:system_time_to_rfc3339(Ms div 1000)).
