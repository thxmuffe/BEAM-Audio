%% Durable desired Device settings. Runtime observations and Session state are not
%% configuration. One serialized owner records changes from every supported client.
-module(swarm_device_config).
-behaviour(gen_server).
-export([calibration_role/0,start_link/0,consent/0,snapshot/0,published/0,change/2,undo/1,redo/1,allowed/1,token/1,policy/1,policy/3,take_control/2,auto_accept/2,auto_grant/2,preset/2,request/2,request_async/2,volume_request/1,answer/3,request_action/3,answer_action/3]).
%% Device resources the Session may ask to use, and requests from other Devices
%% that this Device answers. Each has a policy: always, ask (default) or no.
%% PROTECTED uses still carry a consent flag; the others are recorded choices only.
-define(PROTECTED,[speaker,microphone,calibrate_microphone,calibrate_speaker,dsp,inspect]).
%% config_requests: a host asks every Device to change its settings (ba_config_request).
-define(USES,[location,playback_control,config_requests]).
%% Requests for rights: on_air, and the rights to give rights and ban (grant,
%% ban): rights_requests.
-define(GRANTS,[on_air_requests,rights_requests]).
%% The live resources the speaker and mic buttons act on (owner 2026-11-30):
%% Always follows the Session by itself; once the person presses the button,
%% the choice is Ask and stays theirs, whatever the consent is now.
-define(LIVE,[speaker,microphone]).
-define(ANSWERS,?USES++?GRANTS).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
-define(LIMIT,100).
start_link() -> swarm_device_scope:start_link(?MODULE).
call(Request) -> gen_server:call(swarm_device_scope:ref(?MODULE),Request).
cast(Request) -> gen_server:cast(swarm_device_scope:ref(?MODULE),Request).
consent() -> call(consent).
snapshot() -> call(snapshot).
published() -> maps:get(configuration,copy(),#{}).
copy() ->
    case swarm_published_state:read_shared(swarm_configuration_state) of
        {ok,#{value := Published}} -> Published;
        unknown -> #{}
    end.
change(Patch,Options) -> call({edit,Patch,Options}).
undo(Options) -> call({undo,Options}).
redo(Options) -> call({redo,Options}).
%% An explicit No applies even under automatic approval. A muted live
%% microphone (Ask) is distinct from refusing it for the whole round.
calibration_role() ->
    case published() of
        #{policies := #{calibrate_speaker := no}} -> skip;
        #{policies := #{calibrate_microphone := no}} -> skip;
        #{policies := #{microphone := no}} -> speaker;
        #{policies := _} -> measure;
        _ -> skip
    end.
policy(Key) -> maps:get(Key,maps:get(effective,copy(),#{}),ask).
policy(Key,Value,Options) -> call({policy,Key,Value,Options}).
%% The person pressed the speaker or mic button: they control it now (Ask),
%% and turning it on is their consent.
take_control(Key,On) when (Key=:=speaker orelse Key=:=microphone),is_boolean(On) ->
    call({take_control,Key,On}).
auto_accept(Enabled,Options) -> call({auto_accept,Enabled,Options}).
auto_grant(Enabled,Options) -> call({auto_grant,Enabled,Options}).
%% Something needs a protected use that is off. Always/allowed: ok. No: refused.
%% Ask: one pending request per requester (a Device ID, or <<"local">>) that this
%% Device's user answers in Requests; a declined requester is not asked again
%% until the policy changes. Never blocks the caller.
request(Key,From) -> call({request,Key,From}).
request_async(Key,From) -> cast({request,Key,From}).
%% A calibration's volume this Device has not reached yet (#{from,volume}, or
%% none), shown with the requests: the user can turn the knob.
volume_request(Request) -> cast({volume_request,Request}).
request_action(Key,From,Action) -> call({request_action,Key,From,Action}).
%% Approving one request approves its Device for this kind until the choice
%% changes or the app restarts: ask once per Device, not per track.
answer_action(Key,Id,Allow) -> call({answer_action,Key,Id,Allow}).
%% The user's answer: Allow turns the use on (a normal, recorded change).
answer(Key,Allow,Options) -> call({answer,Key,Allow,Options}).
%% A named bundle of the settings below; only `advanced` leaves them for the person to set.
preset(Name,Options) -> call({preset,Name,Options}).
-define(PRESETS,[friendly,strict,advanced]).
%% What each preset sets: the two top switches and the choices (anything not named asks).
%% Friendly approves everything and trusts everyone (owner 2026-12-22).
preset_values(friendly) -> #{auto_accept => true,auto_grant => true,
    choices => maps:from_keys([rights_requests|?PROTECTED++?USES],always)};
%% Strict asks and never approves by itself. It refuses requests to give rights
%% or ban, and requests to change this Device's settings (owner 2026-12-23).
preset_values(strict) -> #{auto_accept => false,auto_grant => false,choices => #{rights_requests => no,config_requests => no}}.
%% The consent flags a preset's values grant (always, or everything while auto accept is on).
preset_patch(#{auto_accept := Auto,choices := Choices}) ->
    maps:from_list([{K,Auto orelse maps:get(K,Choices,ask)=:=always} || K <- ?PROTECTED]).
%% Read-only, fail-closed view for hot execution paths. Only this owner writes it.
registry() -> swarm_device_scope:registry(swarm_permission_pg).
allowed(Key) ->
    try ets:lookup(swarm_device_scope:table(?MODULE),permissions) of
        [{permissions,C,_,Registry}] -> Registry=/=undefined andalso Registry=:=registry() andalso maps:get(Key,C,false)=:=true;
        _ -> false
    catch error:badarg -> false end.
init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    swarm_device_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    _=swarm_published_state:open(swarm_configuration_state),
    %% The Device starts from its settings: every grant, ON AIR and the standing
    %% choices. Only a first start begins with everything off. Undo history lives
    %% only while the Device runs.
    Gates0=read_gates(swarm_settings:get(automation,#{})),
    %% A Device that has no preset yet: one that already has settings keeps them
    %% (advanced); a new one starts in the default preset (strict in the apps).
    Existing=lists:any(fun(K) -> swarm_settings:get(K,undefined)=/=undefined end,[automation,consent,contacts]),
    Preset=case maps:get(preset,Gates0,undefined) of
        undefined -> case Existing of
            true -> advanced;
            false -> stored_preset(swarm_settings:app(device_default_preset,strict))
        end;
        P -> P
    end,
    {Gates,Fresh}=case {maps:is_key(preset,Gates0),Preset} of
        {false,advanced} -> {Gates0#{preset => advanced},#{}};
        {false,_} -> V=preset_values(Preset),
            {Gates0#{preset => Preset,auto_accept => maps:get(auto_accept,V),auto_grant => maps:get(auto_grant,V),choices => maps:get(choices,V)},preset_patch(V)};
        _ -> {Gates0,#{}}
    end,
    Default=maps:merge(maps:from_keys([broadcast|?PROTECTED],false),Fresh),
    Saved=swarm_settings:get(consent,undefined),
    Consent0=case valid_config(Saved) of true -> Saved;false -> Default end,
    %% Inspect is normally on; Strict asks. Preserve an explicit saved
    %% choice/consent, including Ask, when introducing the new setting.
    KnownInspect=is_map(Saved) andalso maps:is_key(inspect,Saved),
    Inspect=maps:get(inspect,maps:get(choices,Gates,#{}),case KnownInspect of
        true -> ask;false -> case Preset of strict -> ask;_ -> always end end),
    %% A Device that chose Friendly before it covered config requests has them too.
    Friendly=maps:from_list([{config_requests,always} || Preset=:=friendly]),
    Choices=(maps:merge(Friendly,maps:get(choices,Gates,#{})))#{inspect => Inspect},
    Consent=case KnownInspect of
        true -> Consent0;
        false -> Consent0#{inspect => maps:get(auto_accept,Gates,false) orelse Inspect=:=always}
    end,
    ok=swarm_settings:put(consent,Consent),
    S=#{format => 1,revision => 0,cursor => 0,seen => [],
        states => [#{label => <<"Initial audio settings">>,config => Consent,time_ms => erlang:system_time(millisecond)}]},
    ok=validate(S),
    Restored=S#{choices => Choices,auto_accept => maps:get(auto_accept,Gates,false),auto_grant => maps:get(auto_grant,Gates,false),preset => maps:get(preset,Gates,advanced)},
    Kept=maps:merge(Restored,maps:with([kept],Gates)),
    _=save_gates(Kept),
    publish(Kept),publish_view(Kept),changed(),{ok,Kept#{permission_registry => registry()}}.
%% Only well-formed choices are read back; anything else is dropped.
read_gates(Saved) when is_map(Saved) ->
    Gates=read_values(Saved),
    case Saved of #{kept := K} when is_map(K) -> Gates#{kept => read_values(K)};_ -> Gates end;
read_gates(_) -> #{}.
%% The next save rewrites the old key, including any kept preset.
stored_preset(tight) -> strict;
stored_preset(Preset) -> Preset.

read_values(Saved) ->
    Choices=maps:filter(fun(K,V) -> lists:member(K,?PROTECTED++?ANSWERS) andalso
        (lists:member(V,[always,no]) orelse (V=:=ask andalso lists:member(K,?LIVE))) end,
                        case maps:get(choices,Saved,#{}) of C when is_map(C) -> C;_ -> #{} end),
    Base=#{choices => Choices,auto_accept => maps:get(auto_accept,Saved,false)=:=true,auto_grant => maps:get(auto_grant,Saved,false)=:=true},
    case stored_preset(maps:get(preset,Saved,undefined)) of
        %% Wild, removed 2026-12-22: it did the same as Friendly.
        no_control -> (maps:merge(Base,preset_values(friendly)))#{preset => friendly};
        %% A saved Strict follows what Strict means now; any other choice made it advanced.
        strict -> (maps:merge(Base,preset_values(strict)))#{preset => strict,
            choices => maps:merge(maps:with([playback_control],Choices),maps:get(choices,preset_values(strict)))};
        P -> case lists:member(P,?PRESETS) of true -> Base#{preset => P};false -> Base end
    end.
%% Written to the settings after every change to a standing choice.
save_gates(S) -> ok=swarm_settings:put(automation,maps:with([choices,auto_accept,auto_grant,preset,kept],S)),S.
validate(#{format := 1,revision := R,cursor := C,seen := Seen,states := States}) ->
    true=is_integer(R) andalso R>=0,true=is_list(States) andalso length(States)>0 andalso length(States)=< ?LIMIT+1,
    true=is_integer(C) andalso C>=0 andalso C<length(States),true=is_list(Seen) andalso length(Seen)=< ?LIMIT,
    true=lists:all(fun(Id) -> is_binary(Id) andalso byte_size(Id)>0 andalso byte_size(Id)=<128 end,Seen),
    [begin true=valid_config(Config),true=is_binary(Label),true=is_integer(T) end || #{config := Config,label := Label,time_ms := T} <- States],
    true=lists:all(fun(E) -> is_map(E) andalso maps:is_key(config,E) andalso maps:is_key(label,E) andalso maps:is_key(time_ms,E) end,States),ok.
valid_config(C) when is_map(C) ->
    lists:all(fun(K) -> maps:is_key(K,C) end,[broadcast,microphone,speaker]) andalso
    lists:all(fun(K) -> lists:member(K,[broadcast|?PROTECTED]) end,maps:keys(C)) andalso lists:all(fun is_boolean/1,maps:values(C));
valid_config(_) -> false.
current(#{states := States,cursor := C}) -> maps:get(config,lists:nth(C+1,States)).
public(#{states := States,cursor := C,revision := R}=S) ->
    #{revision => R,consent => current(S),policies => maps:from_list([{K,policy_of(K,S)} || K <- ?PROTECTED++?ANSWERS]),auto_accept => auto(S),auto_grant => maps:get(auto_grant,S,false),preset => maps:get(preset,S,advanced),revocation_pending => maps:get(revocation_pending,S,[]),can_undo => C>0 andalso history_allowed(current(S),maps:get(config,lists:nth(max(1,C),States))),can_redo => C+1<length(States) andalso history_allowed(current(S),maps:get(config,lists:nth(min(length(States),C+2),States))),
      undo_label => case C of 0 -> null;_ -> maps:get(label,lists:nth(C+1,States)) end,
      redo_label => case C+1<length(States) of true -> maps:get(label,lists:nth(C+2,States));false -> null end,
      cursor => C,entries => [E#{selected => I=:=C} || {I,E} <- lists:zip(lists:seq(0,length(States)-1),States)],
      requests => [#{key => K,from => F} || {K,Fs} <- lists:sort(maps:to_list(maps:get(requests,S,#{}))),not maps:get(K,current(S),false),F <- Fs]
        ++ [public_action(Action) || Action <- maps:values(live_actions(S))]
        ++ [V#{key => calibration_volume} || #{volume_request := #{}=V} <- [S]]}.

public_action(#{direction := Direction}=Action) when is_atom(Direction) ->
    (maps:with([key,id,from],Action))#{direction => atom_to_binary(Direction)};
public_action(Action) -> maps:with([key,id,from,direction,wants],Action).

handle_call(Request,From,S) ->
    {reply,_,Next}=Result=on_call(Request,From,S),
    [publish_view(Next) || Next=/=S],
    Result.
publish_view(S) ->
    Effective=maps:from_list([{Key,effective_policy(Key,S)} || Key <- ?PROTECTED++?ANSWERS]),
    swarm_published_state:publish(swarm_configuration_state,
        #{configuration => maps:remove(entries,public(S)),effective => Effective}).

on_call(consent,_,S) -> {reply,current(S),S};
on_call({request_action,Key,From,#{id := Id}=Action},_,S) ->
    case effective_policy(Key,S) of
        always -> {reply,ok,S};
        no -> {reply,{error,refused},S};
        %% Each change of settings is asked; a newer request of a kind replaces the older.
        ask when Key=:=config_requests ->
            Same=fun(A) -> maps:with([key,from,kind],A)=:=#{key => Key,from => From,kind => maps:get(kind,Action)} end,
            Actions=maps:filter(fun(_,A) -> not Same(A) end,live_actions(S)),
            case map_size(Actions)>=8 of
                true -> {reply,{error,busy},S};
                false -> changed(),{reply,{error,waiting_for_approval},S#{actions => Actions#{Id => Action#{key => Key,from => From}}}}
            end;
        ask ->
            Actions=live_actions(S),
            Approved=lists:member({Key,From},maps:get(approved,S,[])),
            case Approved orelse map_size(Actions)>=8 orelse lists:any(fun(A) ->
                maps:with([key,from],A)=:=#{key => Key,from => From}
            end,maps:values(Actions)) of
                true when Approved -> {reply,ok,S};
                true -> {reply,{error,busy},S};
                false ->
                    changed(),
                    {reply,{error,waiting_for_approval},S#{actions => Actions#{Id => Action#{key => Key,from => From}}}}
            end
    end;
on_call({answer_action,Key,Id,Allow},_,S) ->
    Actions=live_actions(S),
    case maps:take(Id,Actions) of
        {#{key := Key,from := From}=Action,Rest} ->
            Approved=[A || A <- maps:get(approved,S,[]),A=/={Key,From}]++[{Key,From} || Allow,Key=/=config_requests],
            changed(),{reply,{ok,Action},S#{actions => Rest,approved => Approved}};
        _ -> {reply,{error,request_expired},S#{actions => Actions}}
    end;
on_call({request,Key,From},_,S) when is_binary(From) ->
    case lists:member(Key,?PROTECTED++?ANSWERS) of
        false -> {reply,{error,invalid_configuration},S};
        true ->
            case request_allowed(Key,S) of
                true -> {reply,ok,S};
                false -> case effective_policy(Key,S) of
                    no -> {reply,{error,refused},S};
                    _ -> pending_request(Key,From,S)
                end
            end
    end;
on_call({answer,Key,true,Options},From,S) ->
    case lists:member(Key,?PROTECTED) andalso on_call({edit,#{Key => true},Options},From,S) of
        {reply,ok,Next} -> changed(),{reply,ok,Next#{requests => maps:remove(Key,maps:get(requests,Next,#{}))}};
        false -> {reply,{error,invalid_configuration},S};
        Other -> Other
    end;
on_call({answer,Key,false,_},_,S) ->
    Declined=maps:get(declined,S,#{}),Asked=maps:get(Key,maps:get(requests,S,#{}),[]),
    changed(),
    {reply,ok,S#{requests => maps:remove(Key,maps:get(requests,S,#{})),
                 declined => Declined#{Key => lists:usort(Asked++maps:get(Key,Declined,[]))}}};
on_call(snapshot,_,S) -> {reply,public(S),S};
on_call({policy,Key},_,S) -> {reply,effective_policy(Key,S),S};
%% Trust every Device that asks for a right. Grants nothing on this Device itself.
on_call({auto_grant,Enabled,_},_,S) when is_boolean(Enabled) -> {reply,ok,save_gates(S#{auto_grant => Enabled,preset => advanced})};
%% Accept every request. The stored choices stay as they are and are ignored
%% while this is on. Turning it off is always recorded, even if a stop is pending.
on_call({auto_accept,Enabled,Options},From,S) when is_boolean(Enabled) ->
    Patch=maps:from_list([{K,Enabled orelse stored(K,S)=:=always} || K <- ?PROTECTED]),
    case on_call({edit,Patch,Options},From,S) of
        {reply,ok,Next} -> {reply,ok,save_gates(Next#{auto_accept => Enabled,preset => advanced})};
        {reply,Error,Next} when not Enabled -> {reply,Error,save_gates(Next#{auto_accept => false,preset => advanced})};
        Other -> Other
    end;
%% A preset writes its values as one change (grants first go through the same stop
%% barrier as any other); advanced only marks the choice and changes nothing.
on_call({preset,advanced,_},_,S) -> {reply,ok,save_gates(S#{preset => advanced})};
%% The settings remembered by a preset applied with keep; without any, nothing changes.
on_call({preset,kept,Options},From,S) ->
    case S of
        #{kept := V} ->
            case apply_values(V,Options,From,S) of
                {reply,ok,Next} -> {reply,ok,save_gates(maps:remove(kept,Next))};
                Other -> Other
            end;
        _ -> {reply,ok,S}
    end;
on_call({preset,Name,Options},From,S) ->
    case lists:member(Name,?PRESETS) of
        false -> {reply,{error,invalid_configuration},S};
        true ->
            V=preset_values(Name),
            Choices=maps:merge(maps:with([playback_control],maps:get(choices,S,#{})),maps:get(choices,V)),
            Kept=case maps:get(keep,Options,false) of true -> S#{kept => settings(S)};false -> S end,
            apply_values(V#{preset => Name,choices => Choices},maps:remove(keep,Options),From,Kept)
    end;
%% always is the standing grant; ask and no both keep the grant OFF. Nothing
%% here approves a request: ask only records that the user wants to be asked.
on_call({take_control,Key,On},From,S) ->
    Taken=save_gates(S#{choices => (maps:get(choices,S,#{}))#{Key => ask},preset => advanced}),
    case On andalso not maps:get(Key,current(Taken),false) of
        true -> on_call({edit,#{Key => true},#{}},From,Taken);
        false -> changed(),{reply,ok,Taken}
    end;
on_call({policy,Key,Value,Options},From,S) ->
    Keys=case Key of calibration -> [calibrate_microphone,calibrate_speaker];_ -> [Key] end,
    case {lists:member(Value,[always,ask,no]),lists:all(fun(K) -> lists:member(K,?PROTECTED) end,Keys),lists:member(Key,?ANSWERS)} of
        {true,true,_} ->
            Patch=maps:from_keys(Keys,auto(S) orelse Value=:=always),
            case on_call({edit,Patch,Options},From,S) of
                {reply,ok,Next0} ->
                    Next=Next0#{requests => maps:without(Keys,maps:get(requests,Next0,#{})),declined => maps:without(Keys,maps:get(declined,Next0,#{}))},
                    {reply,ok,lists:foldl(fun(K,Acc) -> choose(K,Value,Acc) end,Next,Keys)};
                Other -> Other
            end;
        {true,_,true} ->
            %% A new choice starts over: Devices approved earlier are asked again.
            Next=choose(Key,Value,S),
            {reply,ok,Next#{actions => live_actions(Next),approved => [A || {K,_}=A <- maps:get(approved,Next,[]),K=/=Key]}};
        _ -> {reply,{error,invalid_configuration},S}
    end;
on_call(Command,_,S) ->
    try operation(Command,S) of
        unchanged -> case maps:get(revocation_pending,S,[]) of [] -> {reply,ok,S};_ -> commit(S,S) end;
        {error,R} -> {reply,{error,R},S};
        Next -> commit(S,Next)
    catch error:badarg -> {reply,{error,invalid_configuration},S};
          error:{badmatch,false} -> {reply,{error,invalid_configuration},S};
          error:function_clause -> {reply,{error,invalid_configuration},S}
    end.
commit(Old,Next) ->
    case maps:get(permission_registry,Old,registry())=:=registry() of
        true -> commit_registered(Old,Next);false -> {reply,{error,permission_registry_lost},Old}
    end.
commit_registered(Old,Next) ->
    Removed=[K || K <- ?PROTECTED,maps:get(K,current(Old),false),not maps:get(K,current(Next),false)],
    Added=[K || K <- ?PROTECTED,not maps:get(K,current(Old),false),maps:get(K,current(Next),false)],
    Pending=maps:get(revocation_pending,Old,[]),
    case {Removed,Added,Pending} of
        {[_|_],[_|_],_} -> {reply,{error,separate_permission_changes_required},Old};
        {_,[_|_],[_|_]} ->
            %% An earlier stop was never confirmed. Retry it now; only if it is
            %% still unconfirmed does the new grant stay blocked.
            case revoke(Pending,maps:get(revocation_executors,Old,[])) of
                ok -> Clear=#{revocation_pending => [],revocation_executors => []},
                      commit_registered(maps:merge(Old,Clear),maps:merge(Next,Clear));
                _ -> {reply,{error,revocation_incomplete},Old}
            end;
        {[],_,[]} ->
            case persist(Next) of
                ok -> publish(Next),changed(),{reply,ok,Next};
                {error,R} -> {reply,{error,R},Old}
            end;
        _ ->
            %% Deny BEFORE stopping or disk I/O. A failure never restores a grant.
            publish(Next),publish_view(Next),Keys=lists:usort(Removed++Pending),
            Stop=revoke(Keys,maps:get(revocation_executors,Old,[])),Saved=persist(Next),changed(),
            case {Stop,Saved} of
                {ok,ok} -> {reply,ok,Next#{revocation_pending => [],revocation_executors => []}};
                {ok,{error,R}} -> {reply,{error,R},Next#{revocation_pending => [],revocation_executors => []}};
                {{error,Failed},_} -> {reply,{error,revocation_incomplete},Next#{revocation_pending => Keys,revocation_executors => Failed}}
            end
    end.
operation(Command,S) ->
    Options=element(tuple_size(Command),Command),true=is_map(Options),
    Id=maps:get(request_id,Options,undefined),Expected=maps:get(expected_revision,Options,maps:get(revision,S)),
    case Id=/=undefined andalso lists:member(Id,maps:get(seen,S)) of
        true -> unchanged;
        false ->
            case Expected=:=maps:get(revision,S) of
                false -> {error,configuration_changed};
                true ->
                    true=Id=:=undefined orelse (is_binary(Id) andalso byte_size(Id)>0 andalso byte_size(Id)=<128),
                    case apply_command(Command,S) of
                        unchanged when Id=:=undefined -> unchanged;
                        unchanged -> S#{seen := lists:sublist([Id|maps:get(seen,S)],?LIMIT)};
                        {error,_}=E -> E;
                        Next -> Next#{revision := maps:get(revision,S)+1,
                            seen := case Id of undefined -> maps:get(seen,S);_ -> lists:sublist([Id|maps:get(seen,S)],?LIMIT) end}
                    end
            end
    end.
apply_command({edit,Patch,_},S) when is_map(Patch) ->
    Old=current(S),New=maps:merge(Old,Patch),true=valid_config(New),
    case New=:=Old of
        true -> unchanged;
        false ->
            Changed=[K || K <- [broadcast|?PROTECTED],maps:get(K,Old,false)=/=maps:get(K,New,false)],
            Label=case Changed of
                [K] -> <<(case maps:get(K,New) of true -> <<"Enable ">>;false -> <<"Disable ">> end)/binary,(atom_to_binary(K))/binary>>;
                _ -> <<"Change audio capabilities">>
            end,
            Entry=#{label => Label,config => New,time_ms => erlang:system_time(millisecond)},
            States=lists:sublist(maps:get(states,S),maps:get(cursor,S)+1)++[Entry],
            Kept=lists:nthtail(max(0,length(States)-?LIMIT-1),States),S#{states := Kept,cursor := length(Kept)-1}
    end;
apply_command({undo,_},#{cursor := 0}) -> {error,nothing_to_undo};
apply_command({undo,_},#{cursor := C}=S) -> history_edit(S,S#{cursor := C-1});
apply_command({redo,_},#{cursor := C,states := States}) when C+1>=length(States) -> {error,nothing_to_redo};
apply_command({redo,_},#{cursor := C}=S) -> history_edit(S,S#{cursor := C+1}).
history_edit(Old,New) -> case history_allowed(current(Old),current(New)) of true -> New;false -> {error,local_approval_required} end.
%% The current grants go to the settings; the settings owner writes them to disk.
persist(S) -> try swarm_settings:put(consent,current(S)) of ok -> ok;_ -> {error,configuration_save_failed}
              catch _:_ -> {error,configuration_save_failed} end.
token(Key) ->
    try ets:lookup(swarm_device_scope:table(?MODULE),permissions) of
        [{permissions,C,T,Registry}] -> case Registry=/=undefined andalso Registry=:=registry() andalso maps:get(Key,C,false) of true -> {ok,maps:get(Key,T)};false -> {error,consent_required} end;
        _ -> {error,consent_required}
    catch error:badarg -> {error,consent_required} end.
publish(S) ->
    C=current(S),{Previous,Tokens}=case ets:lookup(swarm_device_scope:table(?MODULE),permissions) of
        [{permissions,PC,PT,_}] -> {PC,PT};[] -> {#{},#{}} end,
    T=maps:map(fun(K,V) -> case maps:get(K,Previous,undefined)=:=V of
        true -> maps:get(K,Tokens,make_ref());false -> make_ref() end end,C),
    ets:insert(swarm_device_scope:table(?MODULE),{permissions,C,T,registry()}),ok.
%% Told after this call: its new view is published by then, so whoever reacts
%% (the audio Worker) never reads the old consent.
changed() -> self() ! changed,ok.
history_allowed(Old,New) ->
    not lists:any(fun(K) -> maps:get(K,New,false) andalso not maps:get(K,Old,false) end,?PROTECTED).
%% Protected resources require an installed consent flag; an automation switch
%% must not bypass an unfinished stop or grant operation.
request_allowed(Key,S) ->
    case lists:member(Key,?PROTECTED) of
        true -> maps:get(Key,current(S),false);
        false -> effective_policy(Key,S)=:=always
    end.

%% Approval policy is evaluated here for both rights and resource requests.
%% Playback control requires its own standing choice.
effective_policy(Key,S) ->
    Override=case lists:member(Key,?GRANTS) of
        true -> maps:get(auto_grant,S,false);
        false -> auto(S)
    end,
    case Override of true -> always;false -> policy_of(Key,S) end.

live_actions(S) ->
    Now=erlang:monotonic_time(millisecond),
    maps:filter(fun(_,#{key := Key,deadline := Until}) ->
        Until>Now andalso effective_policy(Key,S)=:=ask
    end,maps:get(actions,S,#{})).

%% Privilege wishes already live in gossip (wish:<privilege>). Resource
%% requests live in Device settings until answered; do not duplicate wishes here.
pending_request(Key,From,S) ->
    case lists:member(Key,?PROTECTED) of
        false -> {reply,{error,waiting_for_approval},S};
        true ->
            Requests=maps:get(requests,S,#{}),Pending=maps:get(Key,Requests,[]),
            case lists:member(From,maps:get(Key,maps:get(declined,S,#{}),[])) of
                true -> {reply,{error,declined},S};
                false ->
                    case length(Pending)>=8 orelse lists:member(From,Pending) of
                        true -> {reply,{error,waiting_for_approval},S};
                        false -> changed(),{reply,{error,waiting_for_approval},S#{requests => Requests#{Key => Pending++[From]}}}
                    end
            end
    end.

%% One change: grants first go through the same stop barrier as any other.
apply_values(#{choices := Choices}=V,Options,From,S) ->
    Patch=preset_patch(V),
    %% Approving the microphone never opens it, even if its button was left on.
    _=[swarm_settings:put(mic_live,false) || not maps:get(microphone,current(S),false)],
    %% The barrier takes stops and grants as separate changes: stop first.
    Stops=maps:filter(fun(K,On) -> not On andalso maps:get(K,current(S),false) end,Patch),
    Step=case map_size(Stops) of
        0 -> {reply,ok,S};
        _ -> on_call({edit,Stops,maps:remove(request_id,Options)},From,S)
    end,
    Again=fun(S1) -> case maps:is_key(expected_revision,Options) of
        true -> Options#{expected_revision => maps:get(revision,S1)};false -> Options end end,
    case Step of
        {reply,ok,S1} ->
            case on_call({edit,Patch,Again(S1)},From,S1) of
                {reply,ok,Next} -> {reply,ok,save_gates(Next#{auto_accept => maps:get(auto_accept,V),auto_grant => maps:get(auto_grant,V),choices => Choices,preset => maps:get(preset,V)})};
                Other -> Other
            end;
        Other -> Other
    end.
%% The user's own settings as they now are, grants made another way included.
settings(S) ->
    Now=maps:from_list([{K,policy_of(K,S)} || K <- ?PROTECTED++?ANSWERS]),
    Stored=maps:get(choices,S,#{}),
    maps:merge(maps:with([auto_accept,auto_grant,preset],S),
               #{choices => maps:filter(fun(K,V) -> V=/=ask orelse maps:is_key(K,Stored) end,Now)}).
auto(S) -> maps:get(auto_accept,S,false).
stored(Key,S) -> maps:get(Key,maps:get(choices,S,#{}),ask).
%% The user's own choice for one item. A grant made or taken another way
%% (the capability command, undo) is reported as what it now is.
policy_of(Key,S) ->
    case lists:member(Key,?LIVE) andalso maps:get(Key,maps:get(choices,S,#{}),undefined)=:=ask of
        true -> ask;
        false -> policy_of(Key,stored(Key,S),S)
    end.
policy_of(Key,Stored,S) ->
    case {lists:member(Key,?ANSWERS),maps:get(Key,current(S),false),Stored,auto(S)} of
        {true,_,_,_} -> Stored;
        {_,true,always,_} -> always;
        {_,true,_,true} -> Stored;
        {_,true,_,false} -> always;
        {_,false,always,_} -> ask;
        {_,false,_,_} -> Stored
    end.
choose(Key,ask,S) -> save_gates(S#{choices => maps:remove(Key,maps:get(choices,S,#{})),preset => advanced});
choose(Key,Value,S) -> save_gates(S#{choices => (maps:get(choices,S,#{}))#{Key => Value},preset => advanced}).
handle_cast({request,Key,From},S) ->
    {reply,_,Next}=handle_call({request,Key,From},undefined,S),{noreply,Next};
handle_cast({volume_request,Request},S) ->
    case maps:get(volume_request,S,none) of
        Request -> {noreply,S};
        _ -> Next=S#{volume_request => Request},publish_view(Next),changed(),{noreply,Next}
    end;
handle_cast(_,S) -> {noreply,S}.
handle_info(changed,S) -> swarm_published_state:notify_all(audio_changed),{noreply,S};
handle_info(_,S) -> {noreply,S}.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([revision,cursor],S);(log,_) -> [];(_,_) -> redacted end,Status).

%% Ask every process holding one of these permissions (swarm_device_permission:enter/1)
%% to stop, and wait a bounded time for each.
revoke(Keys,Previous) ->
    try
        Pids=lists:usort(Previous++lists:append([swarm_device_scope:members(swarm_permission_pg,K) || K <- Keys])),
        Requests=[{P,gen_server:send_request(P,{revoke_permissions,Keys})} || P <- Pids],
        Deadline=erlang:monotonic_time(millisecond)+4000,
        Results=[{P,gen_server:wait_response(R,max(0,Deadline-erlang:monotonic_time(millisecond)))} || {P,R} <- Requests],
        case [P || {P,R} <- Results,R=/={reply,ok}] of [] -> ok;Failed -> {error,Failed} end
    catch _:_ -> {error,Previous} end.
