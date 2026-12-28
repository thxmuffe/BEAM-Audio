-module(swarm_sessions_collection_tests).
-include_lib("eunit/include/eunit.hrl").

collection_caller_death_kills_its_session_worker_test() ->
    Caller=spawn(fun() -> receive wait -> ok end end),Owner=monitor(process,Caller),
    {Worker,Ref}=spawn_monitor(fun() -> receive wait -> ok end end),
    S=#{jobs => #{Ref => #{caller_monitor => Owner,pid => Worker}}},
    exit(Caller,kill),
    Down=receive {'DOWN',Owner,process,Caller,_}=D -> D after 1000 -> error(no_down) end,
    ?assertEqual({noreply,S},swarm_sessions:handle_info(Down,S)),
    receive {'DOWN',Ref,process,Worker,killed} -> ok after 1000 -> error(worker_survived) end.

unrelated_caller_does_not_cancel_work_test() ->
    {Worker,Ref}=spawn_monitor(fun() -> receive wait -> ok end end),
    S=#{jobs => #{Ref => #{pid => Worker}}},
    ?assertEqual({noreply,S},swarm_sessions:handle_info({'DOWN',make_ref(),process,self(),normal},S)),
    ?assert(is_process_alive(Worker)),exit(Worker,kill),
    receive {'DOWN',Ref,process,Worker,_} -> ok after 1000 -> error(no_down) end.
