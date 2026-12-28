%% Rights belong to the selected membership. They are promises, not proof
%% of authority. Swarm serializes changes and carries the existing records.
-module(device_rights).
-behaviour(device_api).
-export([commands/0,command/2]).
-export([holds/1,request/1,grant/2,revoke/2,decline/2]).

holds(Right) ->
    case swarm_session:status() of
        #{state := authorized,privileges := Held} -> swarm_privileges:has(Right,Held);
        _ -> false
    end.

request(Right) -> with_right(Right,fun swarm_privileges:request/1).
grant(Peer,Right) -> with_right(Right,fun(W) -> swarm_privileges:give(Peer,W) end).
revoke(Peer,Right) -> with_right(Right,fun(W) -> swarm_privileges:take(Peer,W) end).
decline(Peer,Right) -> with_right(Right,fun(W) -> swarm_privileges:decline(Peer,W) end).

with_right(Right,Apply) when is_atom(Right) -> with_right(atom_to_binary(Right),Apply);
with_right(Name,Apply) ->
    case maps:is_key(Name,maps:get(rights,swarm_device_config:resources())) of
        true -> Apply(swarm_privileges:parse(Name));
        false -> {error,unsupported_right}
    end.

commands() -> [
    {request_privilege,window,action,<<"Ask for a privilege for this Device.">>,
        [{<<"privilege">>,<<"string">>,required,<<"Name of a supported right.">>}]},
    {grant_privilege,window,action,<<"Give a Device a privilege.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"Name of a supported right.">>}]},
    {take_privilege,window,action,<<"Take a privilege from a Device.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"Name of a supported right.">>}]},
    {decline_privilege,window,action,<<"Decline a Device's privilege request.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"Name of a supported right.">>}]},
    {ban_device,window,action,<<"Ban a Device from the Session, or unban it.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"banned">>,<<"boolean">>,required,<<"Ban or unban.">>}]}
].

command(request_privilege,#{<<"privilege">> := Name}) -> request(Name);
command(grant_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> grant(Device,Name);
command(take_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> revoke(Device,Name);
command(decline_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> decline(Device,Name);
%% Ban or Unban a Device for the Session.
command(ban_device,#{<<"device">> := Device,<<"banned">> := Banned}) -> swarm_session:ban(Device,Banned).
