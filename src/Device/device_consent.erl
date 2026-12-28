%% Resource consent is local to the Device, across all its memberships.
%% The settings owner publishes tokens and waits for users to stop on revoke.
-module(device_consent).
-behaviour(device_api).
-export([commands/0,command/2]).
-export([resources/0,allowed/1,enter/1,valid/2,policy/2,policy/3,config_options/1,request/2,answer/3]).

resources() ->
    (swarm_device_config:network_resources())#{uses := [location,config_requests],
        actions => #{config_requests => fun swarm_config_request:answer/2}}.

allowed(Key) -> swarm_device_config:allowed(Key).
enter(Key) -> swarm_device_permission:enter(Key).
valid(Key,Token) -> swarm_device_permission:valid(Key,Token).
policy(Key,Value) -> policy(Key,Value,#{}).
policy(Key,Value,Options) -> swarm_device_config:policy(Key,Value,Options).
request(Key,From) -> swarm_requests:approve(Key,From).
answer(Key,Allow,Options) -> swarm_device_config:answer(Key,Allow,Options).

commands() -> [
    {policy,window,action,<<"Set how this Device answers a kind of request.">>,
        [{<<"key">>,<<"string">>,required,<<"Resource, group or request policy.">>},
         {<<"value">>,<<"string">>,required,<<"always, ask or no.">>}]},
    {answer_consent,window,action,<<"Answer a pending request on this Device.">>,
        [{<<"key">>,<<"string">>,required,<<"Resource or action name.">>},
         {<<"allow">>,<<"boolean">>,required,<<"Allow or decline.">>},
         {<<"id">>,<<"string">>,optional,<<"Request ID for an action.">>}]},
    {auto_accept,window,action,<<"Accept requests without asking.">>,[{<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {auto_grant,window,action,<<"Grant privilege requests without asking.">>,[{<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {preset,window,action,<<"Apply a settings preset.">>,
        [{<<"name">>,<<"string">>,required,<<"friendly, strict, advanced, or kept: the settings remembered by keep.">>},
         {<<"keep">>,<<"boolean">>,optional,<<"Remember the present settings, for a later kept.">>}]},
    {undo,window,action,<<"Undo the last settings change.">>,[]},
    {redo,window,action,<<"Redo the last undone settings change.">>,[]}
].

command(policy,#{<<"key">> := K,<<"value">> := V}=R) ->
    Spec=swarm_device_config:resources(),
    Keys=maps:get(protected,Spec)++maps:get(uses,Spec)++maps:values(maps:get(rights,Spec))++
         maps:keys(maps:get(groups,Spec)),
    Key=named(K,Keys),
    Value=named(V,[always,ask,no]),
    Result=policy(Key,Value,config_options(R)),
    case {Result,maps:find({Key,Value},maps:get(after_policy,Spec,#{}))} of
        {ok,{ok,Apply}} -> ok=Apply();
        _ -> ok
    end,
    Result;
command(answer_consent,#{<<"key">> := K,<<"allow">> := Allow}=R) when is_boolean(Allow) ->
    Spec=swarm_device_config:resources(),
    Actions=maps:get(actions,Spec),
    Key=named(K,maps:get(protected,Spec)++maps:keys(Actions)),
    case maps:find(Key,Actions) of
        {ok,Answer} -> Answer(maps:get(<<"id">>,R),Allow);
        error -> answer(Key,Allow,config_options(R))
    end;
command(auto_accept,#{<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    swarm_device_config:auto_accept(Enabled,config_options(R));
command(auto_grant,#{<<"enabled">> := Enabled}=R) when is_boolean(Enabled) ->
    swarm_device_config:auto_grant(Enabled,config_options(R));
command(preset,#{<<"name">> := Name}=R) ->
    Keep=maps:get(<<"keep">>,R,false)=:=true,
    case Name of
        <<"friendly">> -> swarm_device_config:preset(friendly,(config_options(R))#{keep => Keep});
        <<"strict">> -> swarm_device_config:preset(strict,(config_options(R))#{keep => Keep});
        <<"advanced">> -> swarm_device_config:preset(advanced,config_options(R));
        <<"kept">> -> swarm_device_config:preset(kept,config_options(R));
        _ -> {error,<<"Unknown preset.">>}
    end;
command(undo,R) -> swarm_device_config:undo(config_options(R));
command(redo,R) -> swarm_device_config:redo(config_options(R)).

config_options(R) -> maps:from_list([{K,V} || {Wire,K} <- [{<<"request_id">>,request_id},{<<"expected_revision">>,expected_revision}],
    {ok,V} <- [maps:find(Wire,R)]]).

%% Never turn untrusted text into an atom.
named(Name,Keys) ->
    [Key|_]=[K || K <- Keys,atom_to_binary(K)=:=Name],Key.
