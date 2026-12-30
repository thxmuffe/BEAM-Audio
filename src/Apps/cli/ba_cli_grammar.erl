%% The command grammar:  beamaudio VERB [WHAT] [DEVICE..] [--OPTIONS]
%% What to do, and to what, are plain words; only optional extras take dashes
%% (owner 2026-12-22). No verb is `status`. normalize/1 turns the words into the
%% command tree ba_cli:spec/1 describes. Verbs written as switches (`--stop`)
%% and spelled-out forms (`stop device --devicename X --all`) still work.
-module(ba_cli_grammar).
-export([normalize/1,help/2]).
%% Verbs that take the noun `device` when none is given.
-define(DEVICE_VERBS,["stop","set","call","wait","history","undo","redo"]).
-define(VERBS,["neighbours","new","stop","kill","join","leave","forget","set","call","wait","history","undo","redo",
               "status","get","list","statistics","measure","responsetime","calibrate","inspect","monitor","config","devices","control","web",
               "ui","url","graph","air","report","speaker","microphone"]).
%% A product adds commands (cli_commands) and which of them follow this grammar
%% (cli_verbs). The others get their words as typed.
verbs() -> ?VERBS++application:get_env(ba_device,cli_verbs,[]).

%% --device is short for --devicename.
normalize(Args) -> normal([case A of "--device" -> "--devicename";_ -> A end || A <- Args]).
normal([]) -> ["status"];
%% A question keeps its words as typed.
normal(["/ai"|Rest]) -> ["ai"|Rest];
normal(["ai"|_]=Args) -> Args;
normal(["help"|Rest]) -> normal(Rest++["--help"]);
normal([Word|_]=Args) ->
    case maps:is_key(Word,application:get_env(ba_device,cli_commands,#{})) andalso not lists:member(Word,verbs()) of
        true -> Args;
        false -> standard(Args)
    end.

standard(Args0) ->
    Args=[A || A <- Args0,A=/="--local",A=/="--webserver"],
    Found=case length(Args)=:=length([A || A <- Args0,A=/="--local"]) of
        true -> find_verb(Args);
        false -> {"url",[],Args}
    end,
    case {lists:member("--help",Args),Found} of
        {true,none} -> ["--help"];
        {true,{Verb,_,After}} -> help_path(Verb,After)++["--help"];
        {false,{Verb,Before,After}} -> command(Verb,Before,After);
        %% Only switches (and their values): no verb means status.
        {false,none} -> case Args of [] -> ["status"];["-"++_|_] -> ["status"|Args];_ -> Args end
    end.

%% The first word that is a verb, else the first --verb switch. Switch values
%% (`--devicename X`) are not words; they follow a switch.
find_verb(Args) ->
    case first_word(Args,[]) of none -> flag_verb(Args,[]);Found -> Found end.
first_word([],_) -> none;
first_word(["--"++_=Switch,Value|Rest],Seen) when Value=/=[],hd(Value)=/=$-,Switch=/="--all",Switch=/="--yes",Switch=/="--json" ->
    first_word(Rest,[Value,Switch|Seen]);
first_word([A|Rest],Seen) ->
    case lists:member(A,verbs()) of
        true -> {A,lists:reverse(Seen),Rest};
        false -> case lists:prefix("-",A) of
            true -> first_word(Rest,[A|Seen]);
            false -> none
        end
    end.
flag_verb([],_) -> none;
flag_verb(["--"++Name=Flag|Rest],Seen) ->
    %% `web` is only a word: the switch for it is --ui.
    case lists:member(Name,verbs()) andalso Name=/="web" of
        true -> {Name,lists:reverse(Seen),Rest};
        false -> flag_verb(Rest,[Flag|Seen])
    end;
flag_verb([A|Rest],Seen) -> flag_verb(Rest,[A|Seen]).

%% Short names of longer commands.
command("neighbours",Before,After) -> ["neighbours"|Before++After];
command("ui",Before,After) -> command("web",Before,After);
command("url",Before,After) -> command("get",Before,["web"|After]);
command("graph",Before,After) -> command("monitor",Before,["graph"|After]);
command("measure",Before,["clock_sync"|After]) -> ["measure","--clock-sync"|Before++words("measure",After,Before)];
command("air",Before,[State|After]) when State=:="on";State=:="off" ->
    ["control","--onair",atom_to_list(State=:="on")|Before++words("air",After,Before)];
command("air",_,_) -> throw({cli_error,2,#{error => <<"Say `beamaudio air on` or `beamaudio air off`.">>}});
%% `set WHAT VALUE` is the one form for everything a Device can be told to change.
command("set",Before,["responsetime"|After]) -> command("responsetime",Before,After);
command("set",Before,["config",[K|_]=Key,Value|After]) when K=/=$- ->
    ["config","set",Key,Value|Before++words("set config",After,Before)];
command("set",Before,["config"|After]) -> ["config","set"|Before++After];
command("set",Before,["on-air",State|After]) when State=:="on";State=:="off" -> command("air",Before,[State|After]);
command("set",Before,["on-air"|After]) -> command("air",Before,["on"|After]);
command("set",Before,[What,State|After]) when (What=:="speaker" orelse What=:="mic" orelse What=:="broadcast"),
                                              (State=:="enable" orelse State=:="disable") ->
    ["set","device","--"++State,What|Before++words("set",After,Before)];
command("set",_,[What|_]) when What=:="speaker";What=:="mic";What=:="broadcast" ->
    throw({cli_error,2,#{error => list_to_binary(["Say `beamaudio set ",What," enable` or `beamaudio set ",What," disable`."])}});
command("new",Before,After) ->
    case After of
        ["monitor"|Rest] -> ["new","device","--monitor-only"|silent(named(Before++words("new",Rest,Before)))];
        ["session",[C|_]=Name|Rest] when C=/=$- -> ["new","session","--name",Name|Before++words("new",Rest,Before)];
        ["session"|Rest] -> ["new","session"|Before++Rest];
        ["device"|Rest] -> ["new","device"|Before++words("new",Rest,Before)];
        _ -> ["new","device"|Before++join_switch(words("new",After,Before))]
    end;
command("responsetime",Before,[[C|_]=Value|Rest]) when C=/=$- ->
    ["responsetime",Value|Before++words("responsetime",Rest,Before)];
command("join",Before,[[C|_]=Link|Rest]) when C=/=$- -> ["join","--link",Link|Before++words("join",Rest,Before)];
%% Any other word after `leave` is a Device name.
command("leave",Before,["all"|After]) -> ["leave","--all"|Before++words("leave",After,Before)];
command("leave",Before,[Word|After]=Args) ->
    case re:run(Word,"^(beamaudio://.*|[0-9a-fA-F]{32})$",[{capture,none}]) of
        match -> ["leave","--session",Word|Before++words("leave",After,Before)];
        nomatch -> ["leave"|Before++words("leave",Args,Before)]
    end;
command("forget",Before,["session"|After]) -> ["forget","session"|Before++session_id("forget",After,Before)];
command("forget",Before,After) -> command("forget",Before,["session"|After]);
command("inspect",Before,["session"|After]) -> ["inspect","session"|Before++session_id("inspect",After,Before)];
command("call",Before,["device"|After]) -> ["call","device"|Before++request(After,Before)];
command("call",Before,After) -> command("call",Before,["device"|After]);
command(Verb,Before,[Noun|After]) when Verb=:="get";Verb=:="inspect",Noun=:="streams";Verb=:="inspect",Noun=:="joins";Verb=:="inspect",Noun=:="levels";Verb=:="inspect",Noun=:="logs";Verb=:="inspect",Noun=:="device" ->
    [Verb,Noun|Before++words(Verb,After,Before)];
command(Verb,Before,After) ->
    case {After,lists:member(Verb,?DEVICE_VERBS)} of
        {["device"|Rest],_} when Verb=/="list" -> [Verb,"device"|words(Verb,Rest,Before)++Before];
        {_,true} -> [Verb,"device"|Before++words(Verb,After,Before)];
        {_,false} -> [Verb|Before++words(Verb,After,Before)]
    end.

%% The words right after a verb: its own words become their switches, any other
%% word is a Device name.
words(Verb,Args,Before) ->
    case lists:member(Verb,["config","devices","control"]) of
        true -> Args;
        false -> words(Verb,Args,Before,[],[])
    end.
words(Verb,[[C|_]=Word|Rest]=Args,Before,Switches,Names) when C=/=$- ->
    case {word(Verb,Word),Rest} of
        {{value,Switch},[Value|More]} -> words(Verb,More,Before,Switches++[Switch,Value],Names);
        {{value,Switch},[]} -> [Switch];
        {name,_} ->
            %% A Device named twice is a mistake: leave it for the parser to refuse.
            case lists:member("--devicename",Before++Rest) of
                true -> Switches++Args;
                false -> words(Verb,Rest,Before,Switches,Names++[Word])
            end;
        {Own,_} -> words(Verb,Rest,Before,Switches++Own,Names)
    end;
words(_,Rest,_,Switches,[]) -> Switches++Rest;
words(_,Rest,_,Switches,Names) -> Switches++["--devicename",lists:flatten(lists:join(",",Names))|Rest].

word("status","all") -> []; % it always shows all
word(V,"all") when V=:="stop";V=:="kill";V=:="list";V=:="monitor";V=:="calibrate";V=:="measure";V=:="statistics" -> ["--all"];
word("monitor","graph") -> ["--output","graph"];
word("monitor",W) when W=:="once";W=:="streams";W=:="metrics";W=:="details";W=:="watch" -> ["--"++W];
word("measure",W) when W=:="counters";W=:="start";W=:="stop";W=:="read";W=:="record" -> ["--"++W];
word("wait",W) when W=:="endpoint";W=:="admitted";W=:="ready";W=:="audio-flowing" -> ["--until",W];
word("inspect","state") -> ["--state"];
word(V,"enable") when V=:="set";V=:="new" -> {value,"--enable"};
word("set","disable") -> {value,"--disable"};
word("new","join") -> {value,"--joinsession"};
word(_,_) -> name.

session_id(Verb,[[C|_]=Id|Rest],Before) when C=/=$- -> ["--sessionid",Id|words(Verb,Rest,Before)];
session_id(_,Rest,_) -> Rest.

%% `call snapshot` and `call '{"method":"snapshot"}'` are the same request.
request([[C|_]=Word|Rest]=Args,Before) when C=/=$- ->
    case lists:member("--request",Before++Args) of
        true -> words("call",Args,Before);
        false ->
            Json=case C of ${ -> Word;_ -> "{\"method\":\""++Word++"\"}" end,
            ["--request",Json|words("call",Rest,Before)]
    end;
request(Args,_) -> Args.

%% `new --join LINK` is the existing --joinsession.
join_switch(After) -> [case A of "--join" -> "--joinsession";_ -> A end || A <- After].

%% A monitoring Device plays and captures nothing unless told to.
silent(Args) -> case lists:member("--enable",Args) of true -> Args;false -> ["--enable",""|Args] end.

%% A monitoring Device is the reusable "CLI" Device unless named otherwise.
named(Args) -> case lists:member("--devicename",Args) of true -> Args;false -> ["--devicename","CLI"|Args] end.

%% Where a verb's own help is in the command tree.
help_path("ui",_) -> ["web"];
help_path("url",_) -> ["get","web"];
help_path("graph",_) -> ["monitor"];
help_path("air",_) -> ["control"];
help_path("set",["on-air"|_]) -> ["control"];
help_path("set",["responsetime"|_]) -> ["responsetime"];
help_path("set",["config"|_]) -> ["config","set"];
help_path(Verb,[Noun|_]) ->
    Nouns=#{"new" => ["device","session"],"get" => ["methods","devices","web","session","invitation"],
            "inspect" => ["device","joins","levels","logs","session","streams"],"config" => ["get","set"],"forget" => ["session"],"kill" => ["device"]},
    Own=maps:get(Verb,Nouns,case lists:member(Verb,?DEVICE_VERBS) of true -> ["device"];false -> [] end),
    case lists:member(Noun,Own) of true -> [Verb,Noun];false -> [Verb] end;
help_path(Verb,[]) -> [Verb].

help(Response,Calibration) ->
    "\n"
    "Grammar:  beamaudio VERB [WHAT] [DEVICE..] [--OPTIONS]\n"
    "  What to do, and to what, are plain words. Only optional extras take dashes.\n"
    "  No verb: status. No Device: the default one (AVOIN).\n\n"
    "Look:\n"
    "  beamaudio                        state of the Devices on this machine\n"
    "  beamaudio list                   every Device in the Session\n"
    "  beamaudio monitor                live table of the Session\n"
    "  beamaudio speaker                every speaker in the Session, with its offsets\n"
    "  beamaudio microphone             every microphone in the Session\n"
    "  beamaudio graph                  the Session's graph as JSON\n"
    "  beamaudio report --ui            measurements in the browser; reload for newer ones\n"
    "  beamaudio report --summary       the same in a few kB of JSON, for an AI\n"
    "  beamaudio inspect streams        stream decisions and playback evidence\n"
    "  beamaudio inspect joins          join attempts and connected neighbours\n"
    "  beamaudio inspect levels         recent local or remote audio meters\n"
    "  beamaudio inspect Kitchen        everything one Device knows\n"
    "  beamaudio measure counters all   packet counters of every Device\n"
    "  beamaudio get invitation         the Session's link\n\n"
    "Start and stop:\n"
    "  beamaudio ui                     start the Device with its web UI and open it\n"
    "  beamaudio url                    print the web UI's address\n"
    "  beamaudio new Kitchen            a new Device\n"
    "  beamaudio new Kitchen join LINK enable speaker\n"
    "  beamaudio new monitor join LINK  a Device that only watches\n"
    "  beamaudio new session Party      create a Session; prints its link\n"
    "  beamaudio stop Kitchen           end a Device cleanly (kill: by force)\n"
    "  beamaudio stop all --yes         more than one Device needs --yes\n"
    "  beamaudio devices 5              run 5 numbered Devices (0 stops them)\n"
    "  beamaudio devices 5 --beamvm shared   silent test Devices in one VM\n\n"
    "  beamaudio neighbours [avoid ID | allow ID | prefer ID | reset]   local neighbour policy\n"
    "Session:\n"
    "  beamaudio join LINK              join a Session\n"
    "  beamaudio leave LINK             leave one Session, by its link or ID\n"
    "  beamaudio leave all              leave every Session this Device has open\n\n"
    "Control:\n"
    "  beamaudio set responsetime 90ms  "++Response++"\n"
    "  beamaudio set mic enable         allow speaker, mic or broadcast (or: disable)\n"
    "  beamaudio set on-air             go on air (needs a running Monitor)\n"
    "  beamaudio set on-air off         go off air\n"
    "  beamaudio set config debug true  change a setting\n"
    "  beamaudio call snapshot          any Device API method (get methods lists them)\n"
    "  beamaudio wait ready | history | undo | redo\n\n"
    "Calibrate:\n"++Calibration++
    "  beamaudio measure clock_sync     how well every Device knows the shared time\n"
    "\n"
    "Ask an AI, in private:\n"
    "  beamaudio /ai login              sign in to ChatGPT\n"
    "  beamaudio /ai QUESTION           for example \"Why did the speaker stop?\"\n\n"
    "Options many verbs take:\n"
    "  --device NAME  --select /REGEX/ (Devices by name)  --json  --yes  --timeout 30s\n"
    "`beamaudio --version` prints this BEAM Audio's version.\n"
    "`beamaudio help VERB` lists that verb's options.\n\n".
