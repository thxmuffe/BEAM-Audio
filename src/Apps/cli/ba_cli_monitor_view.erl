%% Terminal output only. No Device queries or Session state.
-module(ba_cli_monitor_view).
-export([print/1,print/3,render/2,safe/1,device_label/1]).

print(Frames) -> io:put_chars(render_frames(Frames,terminal_color(),false)).
print(Frames,Saved,Details) ->
    case terminal_columns() of {ok,_} -> io:put_chars(<<27,"[H",27,"[2J">>);_ -> ok end,
    io:put_chars(render_sessions(Frames,terminal_color(),Saved,Details)).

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
    case [Mark || {Privilege,Mark} <- [{grant,$+},{on_air,$♪},{ban,$⊘}],swarm_privileges:has(Privilege,Held)] of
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
    Last=case Delay>=5 of true -> [pad("On air",Air),Space,"Needs"];false -> fit("On air",Air) end,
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
%% Sound with no fresh level is a missing reading, shown as every other one is.
meter_text(Status,_,_) when Status=:="playing";Status=:="live" -> "-";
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
            Instance=case byte_size(Last)>=6 andalso byte_size(Last)=<16 andalso swarm_hex:valid(Last,byte_size(Last)) of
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

safe(Text) ->
    case unicode:characters_to_list(Text) of
        Chars when is_list(Chars) -> [case C>=32 andalso not (C>=127 andalso C<160) of true -> C;false -> $? end || C <- Chars];
        _ -> "?"
    end.
