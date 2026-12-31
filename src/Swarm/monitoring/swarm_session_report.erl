%% What happened in the Session lately, in a few kB: every Device summarizes its
%% own measurements (ba_device_summary) and this one puts them together. The
%% /ai assistant, the MCP server and `beamaudio report --summary` all use it.
%% Each Device's Inspect setting decides whether it answers.
-module(swarm_session_report).
-export([collect/1,ask/2,clocks/1,part/1,combine/1,finish/4,parallel/2]).
-define(MINUTES,15).
-define(MAX_MINUTES,120).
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
            Read=#{<<"read">> => <<"summary">>,<<"from_ms">> => From,<<"to_ms">> => To},
            case devices(Only) of
                {ok,Known,Asked,Deadline} ->
                    {Part,Helped}=swarm_report_helpers:collect(Read,Asked,Deadline),
                    #{coverage := Coverage}=Report=finish(Part,Known,From,To),
                    {ok,Report#{coverage := Coverage#{through_helpers => Helped},
                                session => swarm_session_scope:current()}};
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
    case devices(Only) of
        {ok,Known,Asked,Deadline} ->
            Ask=fun(Id) -> swarm_inspection:ask(Id,Read,Deadline-erlang:monotonic_time(millisecond)) end,
            {ok,Known,parallel(Ask,Asked)};
        Error -> Error
    end.

%% {ok, Devices known, those asked about, the deadline for reading them}.
devices(Only) ->
    case is_binary(Only) andalso swarm_session_scope:current() of
        Session when is_binary(Session) ->
            Deadline=erlang:monotonic_time(millisecond)+?BUDGET_MS,
            case swarm:ask(devices,#{idle_ms => 2000,timeout_ms => 10000}) of
                {ok,Replies} ->
                    Known=[Row#{id => swarm:peer_id(Peer)} || {Peer,Row} <- Replies],
                    Start=string:uppercase(Only),
                    case [D || #{id := Id}=D <- Known,string:prefix(Id,Start)=/=nomatch] of
                        Asked when Only=:= <<>>;length(Asked)=:=1 ->
                            {ok,length(Known),Asked,Deadline};
                        _ -> {error,unknown_device}
                    end;
                Error -> Error
            end;
        _ -> {error,invalid_request}
    end.

%% Every Device gets its turn: no more reads at once than may run here.
parallel(Ask,Devices) ->
    swarm_parallel:map(fun(#{id := Id}) -> Ask(Id) end,Devices,swarm_collection_limits:limit(history)).

%% A report is made in parts, so that the answers of some Devices can be put
%% together apart from the others (docs/PROXIES.md). part/1 keeps only what the
%% report will use; combine/1 gives the same for any split of the same answers.
part(Answers) ->
    Good=[{Name,Id,V} || {#{name := Name,id := Id},{ok,V}} <- Answers],
    cut(#{answered => length(Good),rows => Good,
      bad => [#{name => Name,id => Id,error => Reason} || {#{name := Name,id := Id},{error,Reason}} <- Answers],
      faults => [F#{<<"device">> => Name} || {Name,_,#{<<"playback">> := #{<<"faults">> := L}}} <- Good,F <- L],
      faults_count => count(<<"playback">>,<<"faults_count">>,Good),
      changes => [C#{<<"device">> => Name} || {Name,_,#{<<"changes">> := #{<<"latest">> := L}}} <- Good,C <- L],
      changes_count => count(<<"changes">>,<<"count">>,Good)}).
combine(Parts) ->
    Sum=fun(Key) -> lists:sum([maps:get(Key,P) || P <- Parts]) end,
    All=fun(Key) -> lists:append([maps:get(Key,P) || P <- Parts]) end,
    cut(#{answered => Sum(answered),rows => All(rows),bad => All(bad),
          faults => All(faults),faults_count => Sum(faults_count),
          changes => All(changes),changes_count => Sum(changes_count)}).
%% The worst rows and faults and the latest changes; equal ones in a fixed order.
cut(#{rows := Rows,faults := Faults,changes := Changes}=P) ->
    P#{rows := top(fun({_,Id,_}=Row) -> {trouble(Row),Id} end,?DETAILED,Rows),
       faults := top(fun(F) -> maps:get(<<"missing_frames">>,F) end,?LISTED,Faults),
       changes := top(fun(C) -> maps:get(<<"at_ms">>,C) end,?LISTED,Changes)}.
top(Key,N,List) -> [X || {_,X} <- lists:sublist(lists:reverse(lists:sort([{Key(X),X} || X <- List])),N)].
count(Part,Key,Good) -> lists:sum([maps:get(Key,maps:get(Part,V)) || {_,_,V} <- Good,maps:get(Part,V)=/=null]).

%% The report of Known Devices from the parts put together.
finish(Part,Known,From,To) ->
    #{answered := Answered,rows := Rows,bad := Bad,faults := Faults,faults_count := FaultsCount,
      changes := Changes,changes_count := ChangesCount}=combine([Part]),
    Requested=Answered+length(Bad),
    #{note => ?NOTE,from => clock(From),to => clock(To),devices_known => Known,devices_answered => Answered,
      coverage => #{expected_devices => null,discovered_devices => Known,
                    devices_requested => Requested,devices_answered => Answered,
                    note => <<"Discovery is partial. Answers do not establish full Session or history coverage.">>},
      not_answered => lists:sublist(lists:sort(fun(#{id := A},#{id := B}) -> A=<B end,Bad),?LISTED),
      not_answered_count => length(Bad),not_answered_left_out => max(0,length(Bad)-?LISTED),
      devices => [device(R,Known) || R <- Rows],devices_left_out => Answered-length(Rows),
      faults => [times(F) || F <- lists:sort(fun(A,B) -> maps:get(<<"from_ms">>,A)=<maps:get(<<"from_ms">>,B) end,Faults)],
      faults_left_out => FaultsCount-length(Faults),
      changes => [times(C) || C <- lists:reverse(Changes)],changes_left_out => ChangesCount-length(Changes)}.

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
