%% The Device API: every command this Device's own user can give it, from an
%% app window, the app's native host or the CLI. Never network RPC: requests
%% to other Devices go through swarm_requests and swarm_reads.
%%
%% commands/0 lists each command once. What the table says is used for:
%%   - who may send it: the app bridge and the web bridge send window (and
%%     host) commands, the CLI any (methods/1);
%%   - read or action, description and parameters for API clients.
%% Each provider declares its commands and handles only its own names.
-module(swarm_device_api).
-export([request/1,tables/0,validate/1,commands/0,methods/1,config_options/1,printable/1]).

-type caller() :: window | host | owner.
-type kind() :: read | action.
-type param() :: {binary(),binary(),required | optional,binary()}.
-type command() :: {atom(),caller(),kind(),binary(),[param()]}.
-export_type([caller/0,command/0]).

-callback commands() -> [command()].
-callback command(atom(),map()) -> ok | null | {ok,term()} | {error,term()} | {ack,map()}.

-callback children() -> [supervisor:child_spec()].
-optional_callbacks([children/0]).

%% The CLI uses one method namespace across all providers.
validate(Providers) ->
    try
        Commands=lists:append([Rows || {_,Rows} <- tables(Providers)]),
        Names=[N || {N,_,_,_,_} <- Commands,is_atom(N)],
        true=length(lists:usort(Names))=:=length(Commands),
        true=length(lists:usort(Providers))=:=length(Providers),
        true=lists:all(fun(M) -> erlang:function_exported(M,command,2) end,Providers),
        ok
    catch error:_ -> {error,invalid_components} end.

%% Every command also takes request_id, which the reply echoes, and session,
%% which Session tab it is for (swarm_sessions). Settings changes take
%% expected_revision, refused if the settings changed meanwhile.
-spec commands() -> [command()].
commands() -> lists:append([Table || {_,Table} <- tables()]).

tables() -> tables(swarm_settings:component(device_apis)).
tables(Providers) ->
    [{?MODULE,local_commands()} | [{Module,Module:commands()} || Module <- Providers]].

local_commands() -> [
    %% ---- The Session as this Device sees it
    {snapshot,window,read,<<"This Device's whole state: Session, members, privileges, audio, settings, requests.">>,[]},
    {list_sessions,window,read,<<"The Session tabs open on this Device (answered by swarm_sessions).">>,[]},
    {measurements,window,action,<<"Live measurements. Status is read-only. Start and stop require the owner. Inspect approval applies.">>,
        [{<<"action">>,<<"string">>,optional,<<"status (default), start or stop.">>},
         {<<"interval_ms">>,<<"integer">>,optional,<<"Sampling interval for start.">>}]},
    {inspect,window,read,<<"Read another Device's capabilities, state or log, under that Device's Inspect policy.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID (64 hex).">>},
         {<<"state">>,<<"boolean">>,optional,<<"true reads its state.">>},
         {<<"streams_before">>,<<"integer">>,optional,<<"Stream decisions before this sequence number.">>},
         {<<"joins_before">>,<<"integer">>,optional,<<"Join events before this sequence number, newest first.">>},
         {<<"after_seq">>,<<"integer">>,optional,<<"For joins, return only events after this cursor; pair with history_id.">>},
         {<<"history_id">>,<<"string">>,optional,<<"Join history generation for after_seq. A mismatch returns retained history.">>},
         {<<"from_ms">>,<<"integer">>,optional,<<"Read level history from UTC milliseconds, inclusive.">>},
         {<<"to_ms">>,<<"integer">>,optional,<<"Last UTC millisecond of the level history range.">>},
         {<<"log">>,<<"string">>,optional,<<"runtime.log or runtime.log.0 through .2. Assistant reads return error summaries. Omit offset for the tail, then use previous_offset for earlier chunks.">>},
         {<<"offset">>,<<"integer">>,optional,<<"Where in the log to start.">>},
         {<<"length">>,<<"integer">>,optional,<<"How much of the log to read.">>},
         {<<"version">>,<<"string">>,optional,<<"The log version from an earlier read.">>}]},
    {ui_get,window,read,<<"Which page this Device's window shows, and the last /ai provider.">>,[]},
    %% ---- Chat
    {send,window,action,<<"Post a message to the Session's Chat, seen by everyone and their assistants. /offset 5 makes this Device play 5 ms later than now (-5: earlier). /friendly, /volume 85%, /speaker external (or system; the on-air right is enough) and /config auto-approve: calibration, speaker ask every Device to change that setting (needs the right to give rights).">>,
        [{<<"text">>,<<"string">>,required,<<"The message, up to 12800 bytes; a long one goes in parts.">>},
         {<<"level">>,<<"string">>,optional,<<"debug: shown only on Devices with debug lines on, never run as a command. Default: a message for everyone.">>}]},
    %% ---- People and rights
    {request_privilege,window,action,<<"Ask for a privilege for this Device.">>,
        [{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {grant_privilege,window,action,<<"Give a Device a privilege.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {take_privilege,window,action,<<"Take a privilege from a Device.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {decline_privilege,window,action,<<"Decline a Device's privilege request.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"privilege">>,<<"string">>,required,<<"grant, on_air or ban.">>}]},
    {ban_device,window,action,<<"Ban a Device from the Session, or unban it.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"banned">>,<<"boolean">>,required,<<"Ban or unban.">>}]},
    {exclude,window,action,<<"Stop or resume talking to a Device from this Device only.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"excluded">>,<<"boolean">>,required,<<"Exclude or not.">>}]},
    {forget_device,window,action,<<"Forget a Device here; a live one may come back.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>}]},
    %% ---- This Device's settings
    {auto_accept,window,action,<<"Accept requests without asking.">>,[{<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {auto_grant,window,action,<<"Grant privilege requests without asking.">>,[{<<"enabled">>,<<"boolean">>,required,<<"On or off.">>}]},
    {preset,window,action,<<"Apply a settings preset.">>,
        [{<<"name">>,<<"string">>,required,<<"friendly, strict, advanced, or kept: the settings remembered by keep.">>},
         {<<"keep">>,<<"boolean">>,optional,<<"Remember the present settings, for a later kept.">>}]},
    {undo,window,action,<<"Undo the last settings change.">>,[]},
    {redo,window,action,<<"Redo the last undone settings change.">>,[]},
    {debug,window,action,<<"Show or hide debug lines in Chat; without enabled, read it.">>,[{<<"enabled">>,<<"boolean">>,optional,<<"On or off.">>}]},
    {ui_set,window,action,<<"Change the page this Device's window shows, or remember the /ai provider.">>,
        [{<<"key">>,<<"string">>,required,<<"view or ai_provider.">>},
         {<<"value">>,<<"string">>,required,<<"view: home, chat, contacts, share or settings; ai_provider: chatgpt, ollama, openrouter or claude.">>}]},
    %% ---- Sessions
    {rename_session,window,action,<<"Rename the Session (needs the right to).">>,[{<<"name">>,<<"string">>,required,<<"New name.">>}]},
    {invitation,window,read,<<"The Session's invitation link: anyone who has it can join.">>,[]},
    {join_session,window,action,<<"Join a Session with an invitation link.">>,
        [{<<"invitation">>,<<"string">>,required,<<"The link.">>},
         {<<"reception">>,<<"string">>,optional,<<"A Reception address to use instead of the link's.">>}]},
    {leave_session,window,action,<<"Leave the current Session.">>,[]},
    {create_session,window,action,<<"Create a new Session here.">>,
        [{<<"name">>,<<"string">>,required,<<"Its name.">>},{<<"receptions">>,<<"array">>,required,<<"Reception addresses; [] for none.">>},
         {<<"nonce">>,<<"string">>,optional,<<"Makes a repeated create the same one.">>}]},
    {new_session,window,action,<<"Open a new, empty Session tab (answered by swarm_sessions).">>,[]},
    {close_session,window,action,<<"Close a Session tab, leaving that Session (answered by swarm_sessions).">>,
        [{<<"session">>,<<"string">>,required,<<"The tab's id from list_sessions.">>}]},
    {forget_saved_session,window,action,<<"Forget a saved Session.">>,[{<<"entry">>,<<"string">>,required,<<"The saved Session's id.">>}]},
    %% ---- The app's native host
    {network_changed,host,action,<<"The network changed; reconnect where a path is stale.">>,
        [{<<"details">>,<<"object">>,optional,<<"What changed, as the platform reports it.">>}]},
    {session_devices,owner,read,<<"Collect which Devices are in the Session.">>,
        [{<<"die_off_ms">>,<<"integer">>,optional,<<"How long answers may stop before collection ends.">>},
         {<<"t_max_ms">>,<<"integer">>,optional,<<"Longest wait.">>}]},
    {configuration,owner,read,<<"This Device's settings, with their revision.">>,[]},
    {config,owner,action,<<"Read one runtime setting, or set it with value.">>,
        [{<<"key">>,<<"string">>,required,<<"The setting.">>},{<<"value">>,<<"any">>,optional,<<"Its new value.">>}]}
  ].

%% The commands a caller may send, as their wire names: the app window its
%% own; the native host those and its own; the CLI every one.
-spec methods(caller()) -> [binary()].
methods(Caller) -> [atom_to_binary(Name) || {Name,For,_,_,_} <- commands(),open(For,Caller)].
open(window,_) -> true;
open(host,Caller) -> Caller=/=window;
open(owner,Caller) -> Caller=:=owner.

%% ---- Requests: a method name in, a reply with the whole snapshot out

request(Request) when is_map(Request) ->
    Wire=maps:get(<<"method">>,Request,null),
    %% Only declared names can dispatch. Never turn caller input into atoms.
    Reply=try run(Wire,Request) of
        {ack,Ack} -> Ack;
        {ok,Data} -> (swarm_device_state:application_snapshot())#{<<"error">> => null,<<"result">> => Data};
        ok -> (swarm_device_state:application_snapshot())#{<<"error">> => null};
        null -> (swarm_device_state:application_snapshot())#{<<"error">> => null};
        {error,R} -> (swarm_device_state:application_snapshot())#{<<"error">> => printable(R)}
    catch _:_ -> (swarm_device_state:application_snapshot())#{<<"error">> => <<"Invalid request or unavailable worker.">>} end,
    maps:merge(Reply,maps:with([<<"request_id">>],Request));
request(_) -> request(#{}).

run(Wire,Request) ->
    case [{M,N} || {M,Table} <- tables(),{N,_,_,_,_} <- Table,atom_to_binary(N)=:=Wire] of
        [{?MODULE,Name}] -> command(Name,Request);
        [{Module,Name}] -> Module:command(Name,Request);
        _ -> {error,<<"Unsupported request.">>}
    end.

%% ---- The handlers, in the table's order

%% The Session as this Device sees it
command(snapshot,_) -> null;
command(measurements,R) -> swarm_measurements:request(R,swarm_settings:component(measurement_sources));
command(inspect,#{<<"device">> := Device,<<"streams_before">> := B}) ->
    swarm_inspection:ask(Device,#{<<"read">> => <<"streams">>,<<"before">> => B});
command(inspect,#{<<"device">> := Device,<<"joins_before">> := B}=R) ->
    swarm_inspection:ask(Device,(maps:with([<<"after_seq">>,<<"history_id">>],R))#{<<"read">> => <<"joins">>,<<"before">> => B});
command(inspect,#{<<"device">> := Device,<<"from_ms">> := F,<<"to_ms">> := T}) ->
    swarm_inspection:ask(Device,#{<<"read">> => <<"levels">>,<<"from_ms">> => F,<<"to_ms">> => T});
command(inspect,R) when is_map_key(<<"from_ms">>,R);is_map_key(<<"to_ms">>,R) -> {error,invalid_request};
command(inspect,#{<<"device">> := Device,<<"log">> := _}=R) ->
    Whole=#{<<"offset">> => 0,<<"length">> => swarm_inspection:chunk_size()},
    Asked=maps:with([<<"log">>,<<"offset">>,<<"length">>,<<"version">>],R),
    swarm_inspection:ask(Device,(maps:merge(Whole,Asked))#{<<"read">> => <<"inspect">>});
command(inspect,#{<<"device">> := Device,<<"state">> := true}) ->
    swarm_inspection:ask(Device,#{<<"read">> => <<"state">>});
command(inspect,#{<<"device">> := Device}) ->
    swarm_inspection:ask(Device,#{<<"read">> => <<"capabilities">>,<<"metrics">> => true});
%% The window's own state (which page is open) is a Device setting like the rest.
command(ui_get,_) -> {ok,swarm_settings:get(ui,#{})};


%% Chat
command(send,#{<<"text">> := Text,<<"level">> := <<"debug">>}) when is_binary(Text) -> swarm_chat:send(Text,debug);
command(send,#{<<"text">> := Text}) when is_binary(Text) -> swarm_chat_command:submit(Text);

%% People and rights
command(request_privilege,#{<<"privilege">> := Name}) -> swarm_privileges:request(swarm_privileges:parse(Name));
command(grant_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> swarm_privileges:give(Device,swarm_privileges:parse(Name));
command(take_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> swarm_privileges:take(Device,swarm_privileges:parse(Name));
command(decline_privilege,#{<<"device">> := Device,<<"privilege">> := Name}) -> swarm_privileges:decline(Device,swarm_privileges:parse(Name));
%% Ban or Unban a Device for the Session.
command(ban_device,#{<<"device">> := Device,<<"banned">> := Banned}) -> swarm_session:ban(Device,Banned);
command(exclude,#{<<"device">> := Id,<<"excluded">> := B}) -> swarm_exclusions:exclude(Id,B);
%% Forget a Device here only; neighbour repair may bring a live one back.
command(forget_device,#{<<"device">> := Device}) -> swarm_session:forget(Device);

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
command(redo,R) -> swarm_device_config:redo(config_options(R));
%% Chat's debug switch: whether this Device gossips its audio report and shows debug lines.
command(debug,#{<<"enabled">> := B}) when is_boolean(B) -> swarm_settings:put(debug,B);
command(debug,_) -> {ok,swarm_settings:get(debug,false)=:=true};
command(ui_set,#{<<"key">> := <<"view">>,<<"value">> := View}) ->
    case lists:member(View,[<<"home">>,<<"chat">>,<<"contacts">>,<<"share">>,<<"settings">>]) of
        true -> _=swarm_settings:update(ui,fun(UI) -> UI#{view => View} end,#{}),ok;
        false -> {error,<<"Unknown page.">>}
    end;
%% The last /ai provider chosen, so a bare /ai listens with it again.
command(ui_set,#{<<"key">> := <<"ai_provider">>,<<"value">> := P}) ->
    case lists:member(P,[<<"chatgpt">>,<<"ollama">>,<<"openrouter">>,<<"claude">>]) of
        true -> _=swarm_settings:update(ui,fun(UI) -> UI#{ai_provider => P} end,#{}),ok;
        false -> {error,<<"Unknown AI provider.">>}
    end;

%% Sessions (list_sessions, new_session and close_session are swarm_sessions')
command(rename_session,#{<<"name">> := Name}) -> swarm_session_operations:rename(Name);
command(invitation,_) -> remember_link(swarm_session:invite(null));
command(join_session,#{<<"invitation">> := Link}=R) ->
    case swarm_join:join(Link,maps:get(<<"reception">>,R,undefined)) of
        ok -> swarm_saved_sessions:link(Link),ok;
        Other -> Other
    end;
command(leave_session,_) -> swarm_join:leave();
%% A Session exists once its invitation link exists: creating one makes its link.
command(create_session,#{<<"name">> := Name,<<"receptions">> := Receptions}=R) ->
    case swarm_join:create(Name,Receptions,maps:get(<<"nonce">>,R,undefined)) of
        ok ->
            %% The Session said its name before its link was saved.
            _=try {ok,Link}=remember_link(swarm_session:invite(null)),{_,I}=swarm_invitation:parse_invitation(Link),
                swarm_saved_sessions:touch(maps:get(<<"session">>,I),Name) catch _:_ -> ok end,ok;
        Other -> Other
    end;
command(forget_saved_session,#{<<"entry">> := Session}) ->
    case swarm_saved_sessions:forget_session(Session) of
        ok -> swarm_sessions:forget(Session);
        Error -> Error
    end;

%% The app's native host
%% NWPath also reports cost, fallback and descriptive metadata changes.
%% Those are not evidence that every working ICE/WebSocket path is stale.
command(network_changed,R) ->
    Details=maps:get(<<"details">>,R,#{<<"source">> => <<"unspecified">>}),
    Reconnect=swarm_network_change:reconnect(Details),
    logger:notice("Network changed: ~ts; reconnect=~p",[json:encode(Details),Reconnect]),
    case Reconnect of
        true ->
            ok=swarm_reception_sup:network_changed(),
            ok=swarm_direct_path:network_changed(),
            ok=swarm_clock:network_changed(),
            swarm_published_state:notify_all(network_changed);
        false -> ok
    end;
command(session_devices,R) ->
    case swarm:ask(devices,#{idle_ms => maps:get(<<"die_off_ms">>,R,2000),timeout_ms => maps:get(<<"t_max_ms">>,R,10000)}) of
        {ok,Known} -> {ok,[Row#{id => swarm:peer_id(Peer)} || {Peer,Row} <- Known]};
        Error -> Error
    end;
command(configuration,_) -> {ok,swarm_device_config:snapshot()};
command(config,#{<<"key">> := K,<<"value">> := V}) -> swarm_settings:configure(K,V);
command(config,#{<<"key">> := K}) -> swarm_settings:lookup(K);

command(_,_) -> {error,<<"Unsupported request.">>}.

%% ---- Helpers

remember_link({ok,Link}=Result) when is_binary(Link) -> swarm_saved_sessions:link(Link),Result;
remember_link(Result) -> Result.

config_options(R) -> maps:from_list([{K,V} || {Wire,K} <- [{<<"request_id">>,request_id},{<<"expected_revision">>,expected_revision}],
    {ok,V} <- [maps:find(Wire,R)]]).

printable(on_air_required) -> <<"You need the On air privilege for this action.">>;
printable(audio_controls_unavailable) -> <<"Audio controls are unavailable in this Session.">>;
printable(owner_or_valid_invitation_required) -> <<"Rejoin using an invitation to recover the shareable link.">>;
printable(revocation_incomplete) -> <<"Permission is OFF, but stopping has not been confirmed. New grants are blocked; retry OFF or restart the app.">>;
printable(grant_required) -> <<"Only a Device with the grant privilege can change privileges.">>;
printable(ban_privilege_required) -> <<"This Device may not ban Devices.">>;
printable(waiting_for_approval) -> <<"Waiting for this Device's approval in Requests.">>;
printable(declined) -> <<"Declined on this Device. Change the choice in Settings to ask again.">>;
printable(refused) -> <<"Not allowed in this Device's Settings.">>;
printable(grant_holder_unavailable) -> <<"No Device that can grant privileges is reachable right now.">>;
printable(local_approval_required) -> <<"Enable this permission explicitly in My Device; history cannot grant access.">>;
printable(configuration_changed) -> <<"Settings changed in another client. Review the latest state and retry.">>;
printable(invalid_session_config) -> <<"Invalid Session name, Reception address or invitation link.">>;
printable(R) when is_binary(R) -> R;
printable(R) when is_atom(R) -> atom_to_binary(R);
printable(R) -> iolist_to_binary(io_lib:format("~p",[R])).
