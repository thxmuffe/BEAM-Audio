-module(swarm_session_log_tests).
-include_lib("eunit/include/eunit.hrl").

event(Reason) -> event(ba_session_device_handler,Reason).
event(Module,Reason) ->
    #{msg => {report,#{label => {supervisor,child_terminated},report =>
        [{supervisor,{local,ba_session_device_sup}},{reason,Reason},
         {offender,[{id,private_id},{mfargs,{Module,start_link,[<<"PRIVATE_ARGUMENT">>]}}]}]}}}.

summary_does_not_forward_exception_data_test() ->
    _=application:stop(ba_device),
    flush(),
    ok=swarm_crash_notices:log(event({{badmatch,<<"PRIVATE_EXCEPTION">>},[]}),#{config => #{recipient => self()}}),
    receive {swarm_crash_notice,Text} ->
        ?assertEqual(<<"System: ba_session_device_handler stopped (badmatch).">>,Text),
        ?assertEqual(nomatch,binary:match(Text,<<"PRIVATE">>))
    after 1000 -> error(no_notice) end.

crashes_of_swarm_modules_are_noticed_test() ->
    ok=swarm_crash_notices:log(event(swarm_gossip_server,{badarg,[]}),#{config => #{recipient => self()}}),
    receive {swarm_crash_notice,Text} -> ?assertEqual(<<"System: swarm_gossip_server stopped (badarg).">>,Text)
    after 1000 -> error(no_notice) end.

flush() -> receive _ -> flush() after 0 -> ok end.

normal_shutdown_and_other_logs_are_ignored_test() ->
    Config=#{config => #{recipient => self()}},
    [ok=swarm_crash_notices:log(event(R),Config) || R <- [normal,shutdown,{shutdown,anything}]],
    ok=swarm_crash_notices:log(#{msg => {string,"ordinary log"}},Config),
    receive {swarm_crash_notice,_} -> error(unexpected_notice) after 0 -> ok end.

stalled_chat_queue_is_bounded_test() ->
    Pid=spawn(fun() -> receive stop -> ok end end),
    try
        [ok=swarm_crash_notices:log(event(killed),#{config => #{recipient => Pid}}) || _ <- lists:seq(1,100)],
        ?assertEqual({message_queue_len,16},process_info(Pid,message_queue_len))
    after exit(Pid,kill) end.
