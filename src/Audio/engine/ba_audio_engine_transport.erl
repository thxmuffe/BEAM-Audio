%% Control transport only. The command protocol and media ownership do not
%% depend on whether the complete native engine is a program, app or extension.
-module(ba_audio_engine_transport).
-export([target/0,connect/2,send/3,close/2,hello/1]).
-ifdef(TEST).
-export([windows_capture_environment/1,windows_engine_host/1]).
-endif.

%% An extension advertises a short-lived endpoint in its private App Group.
%% A stale file after a crash must not select a dead engine on the next launch.
target() ->
    App=case {swarm_settings:env("BA_AUDIO_ENGINE_SOCKET"),swarm_settings:env("BA_AUDIO_ENGINE_PORT")} of
        {false,false} -> program;
        {false,Text} -> {loopback,list_to_integer(Text)};
        {File,_} -> {local,File}
    end,
    case swarm_settings:env("BA_AUDIO_ENGINE_BROADCAST_ENDPOINT") of
        false -> App;
        Path ->
            case file:read_file(Path) of
                {ok,B} when byte_size(B)=<4096 -> extension(B,App);
                _ -> App
            end
    end.

extension(B,App) ->
    try json:decode(B) of
        #{<<"port">> := Port,<<"token">> := Token,<<"instance">> := Instance,<<"expires_ms">> := Until}
                when is_integer(Port),Port>0,Port=<65535,is_binary(Token),byte_size(Token)=:=64,
                     is_binary(Instance),byte_size(Instance)>0,byte_size(Instance)=<64,is_integer(Until) ->
            Now=erlang:system_time(millisecond),
            case Until>Now andalso Until=<Now+10000 of
                true -> {broadcast,Port,Token,Instance};false -> App
            end;
        _ -> App
    catch _:_ -> App end.

connect(program,Opts) ->
    Crash=filename:join(filename:basedir(user_cache,"beam-audio"),
        "engine-crash-"++os:getpid()++"-"++integer_to_list(erlang:unique_integer([positive]))++".txt"),
    ok=filelib:ensure_dir(Crash),
    Exe=maps:get(executable,Opts),
    Output=maps:get(output,Opts,swarm_settings:app(audio_output,device)),
    true=lists:member(Output,[device,null]),
    Args=["--crash-file",Crash,"--output",atom_to_list(Output)]++case os:type() of
        {win32,_} -> ["--parent-pid",os:getpid()];_ -> []
    end,
    {Program,ProgramArgs}=case os:type() of
        {win32,_} ->
            Host=windows_engine_host(Exe),
            case filelib:is_regular(Host) of
                true -> {Host,["--launch",Exe|Args]};
                false -> error({windows_audio_host_missing,Host})
            end;
        _ -> {Exe,Args}
    end,
    PortOptions=[{packet,4},binary,exit_status,use_stdio,hide,{args,ProgramArgs}]++
        case os:type() of
            {win32,_} ->
                Mode=case swarm_settings:app(windows_system_capture) of
                    {ok,Configured} -> Configured;
                    undefined -> swarm_settings:env("BA_WINDOWS_SYSTEM_CAPTURE")
                end,
                windows_capture_environment(Mode);
            _ -> []
        end,
    {program,open_port({spawn_executable,Program},PortOptions),Crash};
connect({loopback,Port},_) -> socket(Port,swarm_settings:env("BA_AUDIO_ENGINE_CRASH_FILE"));
%% A socket file in the app's private folder: on Android every app can reach 127.0.0.1.
connect({local,File},_) ->
    {ok,Socket}=gen_tcp:connect({local,File},0,[local,binary,{packet,4},{active,true}],2000),
    {loopback,Socket,swarm_settings:env("BA_AUDIO_ENGINE_CRASH_FILE")};
connect({broadcast,Port,_,_},_) -> socket(Port,swarm_settings:env("BA_AUDIO_ENGINE_BROADCAST_CRASH_FILE")).

windows_capture_environment(false) -> [];
windows_capture_environment(process) -> [{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","process"}]}];
windows_capture_environment("process") -> [{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","process"}]}];
windows_capture_environment(<<"process">>) -> [{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","process"}]}];
windows_capture_environment(cable) -> [{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","cable"}]}];
windows_capture_environment("cable") -> [{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","cable"}]}];
windows_capture_environment(<<"cable">>) -> [{env,[{"BA_WINDOWS_SYSTEM_CAPTURE","cable"}]}];
windows_capture_environment(Mode) -> error({invalid_windows_system_capture,Mode}).

windows_engine_host(Exe) ->
    filename:join(filename:dirname(Exe),"ba_audio_engine_host.exe").

socket(Port,Crash) ->
    {ok,Socket}=gen_tcp:connect({127,0,0,1},Port,[binary,{packet,4},{active,true},{nodelay,true}],2000),
    {loopback,Socket,Crash}.
hello({broadcast,_,Token,_}) -> #{op => hello,token => Token};
hello(_) -> #{op => hello}.
send(program,Port,C) -> true=port_command(Port,term_to_binary(C)),ok;
send(loopback,Socket,C) -> gen_tcp:send(Socket,term_to_binary(C)).
close(program,Port) -> try port_close(Port) catch error:badarg -> ok end,ok;
close(loopback,Socket) -> gen_tcp:close(Socket).
