%% A supervised resource with one worker per Device, no global registration.
-module(device_sensor).
-behaviour(swarm_device_api).
-export([commands/0,command/2,children/0]).

children() -> [#{id => ?MODULE,start => {gen_event,start_link,[]}}].
commands() -> [{sensor,owner,read,<<"Is the sensor running?">>,[]}].
command(sensor,_) ->
    Sup=swarm_device_scope:ref(swarm_device_sup),
    {_,Pid,_,_}=lists:keyfind(?MODULE,1,supervisor:which_children(Sup)),
    {ok,is_pid(Pid)}.
