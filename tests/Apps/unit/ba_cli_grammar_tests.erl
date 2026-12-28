-module(ba_cli_grammar_tests).
-include_lib("eunit/include/eunit.hrl").
n(Args) -> ba_cli_grammar:normalize(Args).
bare_command_is_status_test() -> ?assertEqual(["status"],n([])),?assertEqual(["status","--json"],n(["--json"])),
    ?assertEqual(["status","--devicename","a"],n(["--devicename","a"])).
verb_as_word_or_switch_test() ->
    ?assertEqual(["stop","device"],n(["stop"])),
    ?assertEqual(["stop","device"],n(["--stop"])),
    ?assertEqual(["stop","device","--devicename","a"],n(["--devicename","a","--stop"])),
    ?assertEqual(["stop","device","--all"],n(["--all","stop"])).
old_forms_are_kept_test() ->
    ?assertEqual(["stop","device","--all"],n(["stop","device","--all"])),
    ?assertEqual(["monitor","--once"],n(["monitor","--once"])),
    ?assertEqual(["monitor"],n(["--monitor"])),
    ?assertEqual(["monitor","--all"],n(["--all","--monitor"])).
local_is_the_default_test() -> ?assertEqual(["stop","device"],n(["--local","stop"])).
new_nouns_test() ->
    ?assertEqual(["new","device"],n(["new"])),
    ?assertEqual(["new","device","--joinsession","L"],n(["new","--join","L"])),
    ?assertEqual(["new","device","--monitor-only","--enable","","--devicename","CLI"],n(["new","monitor"])),
    ?assertEqual(["new","device","--monitor-only","--enable","","--devicename","m","--joinsession","L"],
        n(["--new","monitor","--devicename","m","--joinsession","L"])),
    ?assertEqual(["new","session"],n(["new","session"])).
join_and_leave_test() ->
    ?assertEqual(["join","--link","L"],n(["join","L"])),
    ?assertEqual(["join","--link","L"],n(["--join","L"])),
    ?assertEqual(["leave"],n(["leave"])).
webserver_is_get_web_test() ->
    ?assertEqual(["get","web"],n(["--webserver"])),
    ?assertEqual(["get","web","--devicename","a"],n(["--devicename","a","--webserver"])).
help_is_not_rewritten_test() -> ?assertEqual(["stop","--help"],n(["stop","--help"])).

web_launcher_forms_test() ->
    ?assertEqual(["monitor","--all","--devicename","X"],n(["--all","--monitor","--devicename","X"])),
    ?assertEqual(["stop","device","--timeout","10s"],n(["stop","--timeout","10s"])),
    ?assertEqual(["get","web"],n(["--webserver"])).

ui_test() ->
   
    ?assertEqual(["web"],n(["--ui"])),
    ?assertEqual(["status","--web"],n(["--web"])),
    ?assertEqual(["web","--devicename","x"],n(["--devicename","x","--ui"])),
    ?assertEqual(["web","--web-port","8799"],n(["--ui","--web-port","8799"])).

yes_is_a_switch_not_a_value_test() ->
    ?assertEqual(["stop","device","--all","--yes"],n(["--all","--yes","stop"])),
    ?assertEqual(["kill","--yes","--all"],n(["--yes","--all","kill"])).

%% What to do and to what are plain words (owner 2026-12-22).
plain_words_test_() ->
    [?_assertEqual(Want,n(string:lexemes(Typed," "))) || {Typed,Want} <- [
        {"ui",["web"]},{"ui Room --no-open",["web","--devicename","Room","--no-open"]},{"url",["get","web"]},
        {"stop Kitchen",["stop","device","--devicename","Kitchen"]},{"stop a b --yes",["stop","device","--devicename","a,b","--yes"]},
        {"stop all --yes",["stop","device","--all","--yes"]},{"kill",["kill"]},{"kill Room",["kill","--devicename","Room"]},
        {"kill device --all --yes",["kill","device","--all","--yes"]},
        {"status Room",["status","--devicename","Room"]},{"status all",["status"]},{"list all",["list","--all"]},
        {"monitor all Room",["monitor","--all","--devicename","Room"]},{"monitor once",["monitor","--once"]},
        {"monitor all Room hold",["monitor","--all","--hold","--devicename","Room"]},
        {"graph --wait 5",["monitor","--output","graph","--wait","5"]},{"calibrate all",["calibrate","--all"]},
        {"measure output_sync Room",["measure","--output-sync","--devicename","Room"]},{"measure clock_sync",["measure","--clock-sync"]},
        {"apply Room",["apply","--devicename","Room"]},{"measure counters all",["measure","--counters","--all"]},{"measure stop Room",["measure","--stop","--devicename","Room"]},
        {"new Room join L enable mic",["new","device","--joinsession","L","--enable","mic","--devicename","Room"]},
        {"new monitor join L",["new","device","--monitor-only","--enable","","--devicename","CLI","--joinsession","L"]},
        {"new session Party",["new","session","--name","Party"]},{"join L Room",["join","--link","L","--devicename","Room"]},
        {"forget ID",["forget","session","--sessionid","ID"]},{"inspect Room",["inspect","--devicename","Room"]},
        {"inspect logs Room --tail 9",["inspect","logs","--devicename","Room","--tail","9"]},
        {"get invitation Room",["get","invitation","--devicename","Room"]},{"wait ready Room",["wait","device","--until","ready","--devicename","Room"]},
        {"set enable mic",["set","device","--enable","mic"]},{"set mic enable Room",["set","device","--enable","mic","--devicename","Room"]},
        {"set speaker disable",["set","device","--disable","speaker"]},
        {"set responsetime 200ms Room",["responsetime","200ms","--devicename","Room"]},
        {"set config debug true Room",["config","set","debug","true","--devicename","Room"]},
        {"set on-air Room",["control","--onair","true","--devicename","Room"]},{"set on-air off",["control","--onair","false"]},
        {"leave Room",["leave","--devicename","Room"]},{"leave all Room",["leave","--all","--devicename","Room"]},
        {"leave beamaudio://s/L",["leave","--session","beamaudio://s/L"]},
        {"leave 0123456789abcdef0123456789ABCDEF Room",["leave","--session","0123456789abcdef0123456789ABCDEF","--devicename","Room"]},
        {"status --device a",["status","--devicename","a"]},{"--device a stop",["stop","device","--devicename","a"]},
        {"help set on-air",["control","--help"]},{"help set mic",["set","--help"]},{"air on Room",["control","--onair","true","--devicename","Room"]},
        {"call snapshot Room",["call","device","--request","{\"method\":\"snapshot\"}","--devicename","Room"]},
        {"call {} Room",["call","device","--request","{}","--devicename","Room"]},
        {"call Room --request {}",["call","device","--devicename","Room","--request","{}"]},
        {"config set debug true",["config","set","debug","true"]},{"devices 5",["devices","5"]},
        {"--devicename a stop b",["stop","device","--devicename","a","b"]},
        {"help",["--help"]},{"help ui",["web","--help"]},{"stop all --help",["stop","--help"]},{"help new session",["new","session","--help"]}]].

%% Every example parses against the real command tree.
examples_parse_test_() ->
    Lines=[L || "  beamaudio"++L <- string:split(ba_cli_grammar:help("ms","local"),"\n",all)],
    [?_test(begin
        [Typed|_]=re:split(L,"  +",[{return,list}]),
        [?assertMatch({ok,_,_,_},argparse:parse(n(string:lexemes(re:replace(Part,"\\[|\\]","",[global,{return,list}])," ")),
            ba_cli:spec("."),#{progname => "beamaudio"}),Part) || Part <- string:split(Typed," | ",all)]
    end) || L <- Lines].

capability_needs_a_state_test() -> ?assertThrow({cli_error,2,_},n(["set","mic"])).

response_time_test() ->
    lists:foreach(fun(Args) ->
        ?assertMatch({ok,#{value := "automatic+2",devicename := "Room"},_,_},
                     argparse:parse(n(Args),ba_cli:spec("."),#{progname => "avoin"}))
    end,[["--responsetime","automatic+2","Room"],["--devicename","Room","responsetime","automatic+2"]]),
    {ok,A,_,#{handler := Run}}=argparse:parse(n(["--responsetime","10001"]),ba_cli:spec(".")),
    ?assertThrow({cli_error,2,_},Run(A)).
