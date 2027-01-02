%% Built-in Swarm operations. A standalone host has a fixed command set
%% and needs neither application providers nor an application dispatcher.
-module(swarm_device_api).
-export([commands/0,command/2,request/1,reply/2,printable/1]).

commands() -> [
    %% ---- The Session as this Device sees it
    {snapshot,window,read,<<"This Device's whole state: Session, members, privileges, audio, settings, requests.">>,[]},
    {list_sessions,window,read,<<"The Session tabs open on this Device (answered by swarm_tabs).">>,[]},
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
    {exclude,window,action,<<"Stop or resume talking to a Device from this Device only.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"excluded">>,<<"boolean">>,required,<<"Exclude or not.">>}]},
    {sticky_labels,window,read,<<"List the public sticky label values and their display names.">>,[]},
    {problem_watch,window,read,<<"Read a sample of recent health reports and renew its 20 second Watch.">>,
        [{<<"reports_per_s">>,<<"integer">>,optional,<<"Collector budget, 1 to 50 reports per second, default 20.">>}]},
    {neighbourhoods,window,read,<<"Show local repair preferences and saved direct-neighbour avoidance.">>,[]},
    {set_neighbourhoods,window,action,<<"Replace this run's repair preferences. An empty object resets ranking.">>,
        [{<<"preferences">>,<<"object">>,required,<<"Roles, preferred Device IDs and proximity bands.">>}]},
    {avoid_device,window,action,<<"Avoid or allow a direct neighbour in this Swarm, including after rejoining.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>},{<<"avoid">>,<<"boolean">>,required,<<"True to avoid, false to allow.">>}]},
    {forget_device,window,action,<<"Forget locally and avoid direct reconnection until allowed.">>,
        [{<<"device">>,<<"string">>,required,<<"Device ID.">>}]},
    %% ---- This Device's settings
    {debug,window,action,<<"Show or hide debug lines in Chat; without enabled, read it.">>,[{<<"enabled">>,<<"boolean">>,optional,<<"On or off.">>}]},
    {ui_set,window,action,<<"Change the page this Device's window shows, or remember the /ai provider.">>,
        [{<<"key">>,<<"string">>,required,<<"view or ai_provider.">>},
         {<<"value">>,<<"string">>,required,<<"view: home, chat, contacts, share or settings; ai_provider: chatgpt, ollama, openrouter or claude.">>}]},
    %% ---- Sessions
    {rename_session,window,action,<<"Rename the Session (needs the right to).">>,[{<<"name">>,<<"string">>,required,<<"New name.">>}]},
    {start_job,window,action,<<"Create a temporary job Session and invite a few Devices of this Session.">>,
        [{<<"workers">>,<<"integer">>,required,<<"How many to invite, 1 to 16.">>},
         {<<"task">>,<<"string">>,optional,<<"What the members are to do, named in their software.">>},
         {<<"settings">>,<<"object">>,optional,<<"The task's settings.">>}]},
    {end_job,window,action,<<"End a job this Device started.">>,[{<<"job">>,<<"string">>,required,<<"Its ID.">>}]},
    {job_graphs,window,read,<<"Fetch the graphs a graph job of this Device has collected.">>,
        [{<<"job">>,<<"string">>,required,<<"Its ID.">>},{<<"limit">>,<<"integer">>,optional,<<"The most graphs to take, 50 by default.">>}]},
    {jobs,window,read,<<"The job Sessions this Device is in.">>,[]},
    {invitation,window,read,<<"The Session's invitation link: anyone who has it can join.">>,[]},
    {join_session,window,action,<<"Join a Session with an invitation link.">>,
        [{<<"invitation">>,<<"string">>,required,<<"The link.">>},
         {<<"allow_remote_control">>,<<"boolean">>,optional,<<"Approves remote control for a link that asks for it.">>},
         {<<"reception">>,<<"string">>,optional,<<"A Reception address to use instead of the link's.">>}]},
    {leave_session,window,action,<<"Leave the current Session.">>,[]},
    {create_session,window,action,<<"Create a new Session here.">>,
        [{<<"name">>,<<"string">>,required,<<"Its name.">>},{<<"receptions">>,<<"array">>,required,<<"Reception addresses; [] for none.">>},
         {<<"nonce">>,<<"string">>,optional,<<"Makes a repeated create the same one.">>}]},
    {new_session,window,action,<<"Open a new, empty Session tab (answered by swarm_tabs).">>,[]},
    {close_session,window,action,<<"Close a Session tab, leaving that Session (answered by swarm_tabs).">>,
        [{<<"session">>,<<"string">>,required,<<"The tab's id from list_sessions.">>}]},
    {forget_saved_session,window,action,<<"Forget a saved Session.">>,[{<<"entry">>,<<"string">>,required,<<"The saved Session's id.">>}]},
    %% ---- Groups: a local name for one Session's link, never a resolved Device list.
    {group_set,window,action,<<"Save an invitation link under a local group name.">>,
        [{<<"group">>,<<"string">>,optional,<<"The group's name; default \"\" if omitted.">>},
         {<<"link">>,<<"string">>,required,<<"The invitation link to save.">>}]},
    {group_forget,window,action,<<"Forget a local group name.">>,[{<<"group">>,<<"string">>,required,<<"The group's name.">>}]},
    {group_list,window,read,<<"The locally saved groups.">>,[]},
    {group_send,window,action,<<"Send commands to every Device in a group's Session (swarm_tabs routes it into that Session).">>,
        [{<<"group">>,<<"string">>,required,<<"The group's name.">>},
         {<<"commands">>,<<"list">>,required,<<"join_session, leave_session, policy or config requests.">>}]},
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

request(Request) ->
    reply(Request,fun network_command/2).

network_command(<<"readiness">>,Request) -> swarm_device_state:command(readiness,Request);
network_command(Wire,Request) ->
    case [N || {N,_,_,_,_} <- commands(),atom_to_binary(N)=:=Wire] of
        [Name] -> command(Name,Request);
        _ -> {error,<<"Unsupported request.">>}
    end.

%% Keep the same snapshot, acknowledgement and request ID on both paths.
reply(Request,Dispatch) when is_map(Request) ->
    Wire=maps:get(<<"method">>,Request,null),
    %% Only declared names can dispatch. Never turn caller input into atoms.
    Reply=try Dispatch(Wire,Request) of
        {ack,Ack} -> Ack;
        {ok,Data} -> (swarm_device_state:application_snapshot())#{<<"error">> => null,<<"result">> => Data};
        ok -> (swarm_device_state:application_snapshot())#{<<"error">> => null};
        null -> (swarm_device_state:application_snapshot())#{<<"error">> => null};
        {error,R} -> (swarm_device_state:application_snapshot())#{<<"error">> => printable(R)}
    catch _:_ -> (swarm_device_state:application_snapshot())#{<<"error">> => <<"Invalid request or unavailable worker.">>} end,
    maps:merge(Reply,maps:with([<<"request_id">>],Request));
reply(_,Dispatch) -> reply(#{},Dispatch).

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
command(exclude,#{<<"device">> := Id,<<"excluded">> := B}) -> swarm_exclusions:exclude(Id,B);
command(sticky_labels,_) -> {ok,swarm_sticky_labels:values()};
command(problem_watch,R) -> swarm_watch:problems(maps:get(<<"reports_per_s">>,R,20));
command(neighbourhoods,_) -> swarm_membership:neighbourhoods();
command(set_neighbourhoods,#{<<"preferences">> := Input}) ->
    swarm_membership:set_neighbourhoods(Input);
command(avoid_device,#{<<"device">> := Peer,<<"avoid">> := Flag}) when is_boolean(Flag) ->
    swarm_membership:avoid(Peer,Flag);
command(forget_device,#{<<"device">> := Device}) -> swarm_membership:forget(Device);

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

%% Sessions (list_sessions, new_session and close_session are swarm_tabs')
command(rename_session,#{<<"name">> := Name}) -> swarm_session_operations:rename(Name);
command(invitation,_) -> remember_link(swarm_membership:invite(null));
command(join_session,#{<<"invitation">> := Link}=R) ->
    %% The person approved remote control with the join: that changes the setting.
    _=case R of
        #{<<"allow_remote_control">> := true} ->
            case swarm_invitation:parse_invitation(Link) of
                {_,#{<<"remote_control">> := true}} ->
                    swarm_settings:configure(<<"allow_remote_control">>,<<"always">>);
                _ -> ok
            end;
        _ -> ok
    end,
    case swarm_join:join(Link,maps:get(<<"reception">>,R,undefined)) of
        ok -> swarm_saved_sessions:link(Link),ok;
        Other -> Other
    end;
command(start_job,#{<<"workers">> := Workers,<<"task">> := Task}=R) when is_binary(Task),byte_size(Task)=<32 ->
    swarm_jobs:start(Workers,#{<<"task">> => Task,<<"settings">> => maps:get(<<"settings">>,R,#{})});
command(start_job,#{<<"workers">> := Workers}) -> swarm_jobs:start(Workers);
command(end_job,#{<<"job">> := Job}) -> swarm_jobs:stop(Job);
command(jobs,_) -> swarm_jobs:list();
command(job_graphs,#{<<"job">> := Job}=R) -> swarm_job_graph:fetch(Job,maps:get(<<"limit">>,R,50));
command(leave_session,_) -> swarm_join:leave();
%% Groups (AVOIN plan, 2026-12-31): a local name for one Session's link, so a
%% later command can name the Session instead of repeating its invitation.
%% "" (the default group's name) is itself a valid, if blunt, choice.
command(group_set,#{<<"link">> := Link}=R) ->
    _=swarm_remote_groups:set(maps:get(<<"group">>,R,<<>>),Link),ok;
command(group_forget,#{<<"group">> := Name}) -> _=swarm_remote_groups:forget(Name),ok;
command(group_list,_) -> {ok,swarm_remote_groups:list()};
%% swarm_tabs already ran this inside the group's own Session (its
%% prepare/3 clause); here it is only the remote control command itself.
command(group_send,#{<<"commands">> := Commands}) -> swarm_remote_control:send(Commands);
%% A Session exists once its invitation link exists: creating one makes its link.
command(create_session,#{<<"name">> := Name,<<"receptions">> := Receptions}=R) ->
    Options=maps:merge(#{remote_control => maps:get(<<"remote_control">>,R,false)},
        case R of #{<<"seed">> := Seed,<<"expires">> := Expires} -> #{seed => Seed,expires => Expires};_ -> #{} end),
    case swarm_join:create(Name,Receptions,maps:get(<<"nonce">>,R,undefined),Options) of
        ok ->
            %% The Session said its name before its link was saved.
            _=try {ok,Link}=remember_link(swarm_membership:invite(null)),{_,I}=swarm_invitation:parse_invitation(Link),
                swarm_saved_sessions:touch(maps:get(<<"session">>,I),Name) catch _:_ -> ok end,ok;
        Other -> Other
    end;
command(forget_saved_session,#{<<"entry">> := Session}) ->
    case swarm_saved_sessions:forget_session(Session) of
        ok -> swarm_tabs:forget(Session);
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
