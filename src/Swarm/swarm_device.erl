%% Local Device handles. Additional Devices run without hardware.
-module(swarm_device).
-export([start/1,start/2,start_in/3,stop/1,current/0,run/2,id/1,request/2]).
-export_type([device/0,handle/0]).
-type device() :: default | handle().
-opaque handle() :: {device,pid(),ets:tid()}.

-spec start(#{name := binary(),root => file:filename()}) -> {ok,handle()} | {error,term()}.
start(Options) -> start(Options,#{}).

start(#{name := Name}=Options,Providers) when is_binary(Name),byte_size(Name)>0,byte_size(Name)=<96 ->
    %% A host may persist Devices under a dedicated root. Hex encoding keeps
    %% arbitrary names within one directory and distinct on case-folding disks.
    Dir=case maps:find(root,Options) of
        error -> false;
        {ok,Root} -> filename:absname(filename:join(unicode:characters_to_list(Root),binary_to_list(binary:encode_hex(Name))))
    end,
    start_in(Name,Dir,Providers).

%% The CLI has already reserved a private directory for this name.
start_in(Name,Dir,Providers) ->
    Spec=#{id => Name,start => {swarm_device_sup,start_link,[Name,Dir,Providers]},
           type => supervisor,shutdown => infinity,restart => temporary},
    case whereis(swarm_devices) of
        undefined -> {error,host_not_started};
        Host -> start_child(Host,Spec)
    end.

start_child(Host,Spec) ->
    case supervisor:start_child(Host,Spec) of
        {ok,_,Device} -> {ok,Device};
        {error,{invalid_components,_}} -> {error,invalid_components};
        Error -> Error
    end.

-spec stop(handle()) -> ok.
stop({device,Pid,_}=Device) ->
    check(Device),
    gen_server:stop(Pid,shutdown,infinity).

-spec current() -> device().
current() -> swarm_device_scope:current().
-spec id(device()) -> binary().
id(Device) -> run(Device,fun swarm_authentication:device_id/0).

-spec run(device(),fun(() -> T)) -> T.
run(Device,Fun) ->
    check(Device),
    swarm_device_scope:run(Device,fun() -> swarm_session_scope:run(undefined,Fun) end).

check(default) -> ok;
check({device,Pid,Index}) when is_pid(Pid) ->
    case ets:info(Index,owner) of
        Pid -> ok;
        _ -> error(device_stopped)
    end.

request(Device,Command) -> run(Device,fun() -> swarm_sessions:request(Command) end).
