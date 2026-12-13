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
