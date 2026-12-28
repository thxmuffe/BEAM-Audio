%% Disposable integration harness; never packaged in the runtime.
-module(ba_sessions_probe).
-export([main/0,loop/0]).
main() ->
 application:load(ba_device),
 application:set_env(ba_device,audio_automation,false),application:set_env(ba_device,clock_reference,system),
 logger:set_primary_config(level,critical),{ok,_}=beamaudio:start(),loop().
loop() -> case io:get_line("") of eof -> ok=swarm_settings:flush(),halt();L ->
 try json:decode(unicode:characters_to_binary(L)) of
  #{<<"method">> := <<"connections">>} -> emit(#{count => map_size(swarm_reception_sup:connections())});
  Command -> emit(swarm_sessions:request(Command))
 catch C:R:St -> emit(#{error => iolist_to_binary(io_lib:format("~p:~p ~p",[C,R,St]))}) end,loop() end.
emit(R) -> io:put_chars([json:encode(R),"\n"]).
