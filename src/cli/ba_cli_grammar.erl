%% The command grammar:  beamaudio [SELECTOR..] [VERB [NOUN] [ARGUMENT]] [SWITCHES]
%% A verb is a word or a --switch (`stop` = `--stop`); a verb without its noun
%% acts on a Device (`stop` = `stop device`); no verb is `status`. normalize/1
%% rewrites that into the command tree ba_cli:spec/1 describes, which also keeps
%% working as written.
-module(ba_cli_grammar).
-export([normalize/1,help/0]).
%% Verbs that take the noun `device` when none is given.
-define(DEVICE_VERBS,["stop","set","call","wait","history","undo","redo"]).
-define(VERBS,["new","stop","kill","join","leave","forget","set","call","wait","history","undo","redo",
               "status","get","list","statistics","measure","calibrate","inspect","monitor","config","devices","control","web"]).

normalize([]) -> ["status"];
normalize(Args0) ->
    Args1=web(drop(Args0,"--local")),
    case lists:member("--help",Args1) of
        true -> Args1;
        false -> verb(Args1)
    end.

%% `--ui` alone starts the default Device with its web UI and opens the browser.
web(Args) ->
    case lists:member("--ui",Args) of
        false -> Args;
        true ->
            Rest=drop(Args,"--ui"),
            case find_verb(Rest) of
                none -> ["web"|Rest];
                _ -> Rest
            end
    end.

verb(Args) ->
    case Args of
        ["--webserver"|Rest] -> ["get","web"|Rest];
        _ -> case find_verb(Args) of
            {word,Verb,Before,After} -> noun(Verb,Before,After);
            {flag,Verb,Before,After} -> noun(Verb,Before,After);
            none -> case lists:member("--webserver",Args) of
                true -> ["get","web"|drop(Args,"--webserver")];
                %% Only switches (and their values): no verb means status.
                false -> case hd(Args) of "-"++_ -> ["status"|Args];_ -> Args end
            end
        end
    end.

%% The first word that is a verb, else the first --verb switch. Switch values
%% (`--devicename X`) are not words; they follow a switch.
find_verb(Args) ->
    case first_word(Args,[]) of
        {ok,Verb,Before,After} -> {word,Verb,Before,After};
        none -> flag_verb(Args,[])
    end.
first_word([],_) -> none;
first_word(["--"++_=Switch,Value|Rest],Seen) when Value=/=[],hd(Value)=/=$-,Switch=/="--all",Switch=/="--yes",Switch=/="--json" ->
    first_word(Rest,[Value,Switch|Seen]);
first_word([A|Rest],Seen) ->
    case lists:member(A,?VERBS) of
        true -> {ok,A,lists:reverse(Seen),Rest};
        false -> case lists:prefix("-",A) of
            true -> first_word(Rest,[A|Seen]);
            false -> none
        end
    end.
flag_verb([],_) -> none;
flag_verb(["--"++Name=Flag|Rest],Seen) ->
    %% `web` is only a word: the switch for it is --ui.
    case lists:member(Name,?VERBS) andalso Name=/="web" of
        true -> {flag,Name,lists:reverse(Seen),Rest};
        false -> flag_verb(Rest,[Flag|Seen])
    end;
flag_verb([A|Rest],Seen) -> flag_verb(Rest,[A|Seen]).

%% Verb, then its noun, then everything else.
noun("new",Before,After) ->
    case After of
        ["monitor"|Rest] -> ["new","device","--monitor-only"|silent(named(Before++Rest))];
        ["device"|Rest] -> ["new","device"|Before++Rest];
        ["session"|Rest] -> ["new","session"|Before++Rest];
        _ -> ["new","device"|Before++join_switch(After)]
    end;
noun("join",Before,After) ->
    case After of
        [Link|Rest] when Link=/=[],hd(Link)=/=$- -> ["join","--link",Link|Before++Rest];
        _ -> ["join"|Before++After]
    end;
noun("leave",Before,After) -> ["leave"|Before++After];
noun(Verb,Before,After) ->
    case lists:member(Verb,?DEVICE_VERBS) of
        true -> case After of
            ["device"|_] -> [Verb|After++Before];
            _ -> [Verb,"device"|Before++After]
        end;
        false -> [Verb|Before++After]
    end.

%% `new --join LINK` is the existing --joinsession.
join_switch(After) -> [case A of "--join" -> "--joinsession";_ -> A end || A <- After].

%% A monitoring Device plays and captures nothing unless told to.
silent(Args) -> case lists:member("--enable",Args) of true -> Args;false -> ["--enable",""|Args] end.

%% A monitoring Device is the reusable "CLI" Device unless named otherwise.
named(Args) -> case lists:member("--devicename",Args) of true -> Args;false -> ["--devicename","CLI"|Args] end.

drop(Args,Item) -> [A || A <- Args,A=/=Item].

help() ->
    "\n"
    "Grammar:  beamaudio [SELECTOR..] [VERB [NOUN] [ARGUMENT]] [SWITCHES]\n"
    "  A verb is a word or a switch: `beamaudio stop` = `beamaudio --stop`.\n"
    "  No selector: the default local Device. No verb: status.\n\n"
    "Selectors:\n"
    "  (none), --local        the default local Device\n"
    "  --devicename NAME      Devices by name (comma separated)\n"
    "  --deviceid ID          one Device by ID\n"
    "  --select /REGEX/       Devices whose name matches (local Devices, or the Session's with list)\n"
    "  --all                  every Device in scope\n\n"
    "Verbs:\n"
    "  new [device|monitor|session]   a Device; a monitoring Device that plays no audio; a Session\n"
    "  stop | kill                    end a Device cleanly | force-kill it (more than one Device needs --yes)\n"
    "  join LINK | leave              join a Session | leave it\n"
    "  status | list | get | measure | inspect   read\n"
    "  monitor                        live table of the Session\n"
    "  set | config get/set | call | wait | history | undo | redo   control\n"
    "  --ui                           start the Device with its web UI and open the browser\n"
    "  --webserver                    print the Device's web URL\n\n"
    "Examples:\n"
    "  beamaudio                                  status of the default Device\n"
    "  beamaudio new --join LINK --enable speaker a new Device that joins a Session\n"
    "  beamaudio new monitor --join LINK          a monitoring Device\n"
    "  beamaudio new session                      create a Session; prints its link\n"
    "  beamaudio join LINK                        the default Device joins\n"
    "  beamaudio leave                            ... and leaves\n"
    "  beamaudio get invitation                   print the Session's link\n"
    "  beamaudio --ui                             start the Device with its web UI and open it\n"
    "  beamaudio --webserver                      print the web URL\n"
    "  beamaudio --all --monitor                  watch every Device in the Session\n"
    "  beamaudio --all measure --counters --json  packet counters of every Device\n"
    "  beamaudio --devicename NAME --stop         stop one Device\n"
    "  beamaudio stop --all                       stop every local Device\n"
    "  beamaudio config set debug true --mac      change a setting, also in the Mac app's file\n\n"
    "`beamaudio VERB --help` lists that verb's switches. The older forms\n"
    "(`stop device`, `monitor`, ...) still work.\n\n".
