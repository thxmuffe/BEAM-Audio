%% Runs in the owning Session so rights, settings and revisions change together.
-module(ba_session_policy).
-behaviour(swarm_session_policy).
-behaviour(swarm_gossip_owners).
-export([init/0,session_changed/1,handle_call/3,handle_cast/2,folded/2]).
-export([broadcast/1,off_air/0,join_consent/0,silence/1,gossip_topic/1,gossip_event/1]).

init() -> swarm_published_state:open(response_control).
session_changed(S) -> ba_response_setting:session_changed(S).
folded(Peer,Summary) -> ba_delay_watch:folded(Peer,Summary).

silence(Target) when Target=:= <<"all">>;Target=:= <<"microphones">>;Target=:= <<"broadcasts">> ->
    gen_server:call(swarm_scope:ref(swarm_membership),{silence,Target});
silence(_) -> {error,invalid_silence_target}.

%% One local choice across active Sessions. Each still needs its own right.
%% It is saved (on_air_wanted), so that a Device that restarts goes on air again
%% (experiment, owner 2027-01-02; may be removed).
broadcast(B) when is_boolean(B) ->
    ok=swarm_settings:put(on_air_wanted,B),
    ok=swarm_join:set_consent(broadcast,B),
    [gen_server:cast(swarm_scope:name(Scope,swarm_join),{consent,broadcast,B})
     || Scope <- other_sessions()],ok.

join_consent() ->
    Wanted=lists:any(fun(Scope) -> swarm_scope:run(Scope,fun() ->
        swarm_published_state:get(swarm_join_state,[consent,broadcast],false) end) end,other_sessions()),
    #{broadcast => Wanted orelse swarm_settings:get(on_air_wanted,false)=:=true}.
%% Taken off air by a stop or a lost right: nothing to resume after a restart.
off_air() ->
    [swarm_settings:put(on_air_wanted,false) || swarm_settings:get(on_air_wanted,false)=:=true],
    swarm_join:revoke(broadcast).
other_sessions() -> swarm_scope:scopes(swarm_join)--[swarm_scope:current()].

handle_call({silence,Target},_,S) ->
    case swarm_privileges:holds(on_air,S) of
        false -> {reply,{error,on_air_required},S};
        true ->
            ok=swarm_gossip:promise(<<"silence:",Target/binary>>,true),
            silence_local(Target),
            {reply,ok,S}
    end;
handle_call(response_setting,_,S) -> {reply,ba_response_setting:setting(S),S};
handle_call(response_control,_,S) -> {reply,ba_response_setting:control(S),S};
handle_call({response_time,Request},_,S) -> reply(ba_response_setting:select(Request,S));
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
reply({Reply,S}) -> {reply,Reply,S}.

%% One action, never a saved mute. Revoke capture before waking the workers.
silence_local(Target) ->
    [off_air() || Target=/= <<"microphones">>],
    [swarm_settings:put(mic_live,false) || Target=/= <<"broadcasts">>,swarm_settings:get(mic_live,false)=:=true],
    swarm_published_state:notify(silence,Target).

handle_cast({silence,Author,Target},#{state := authorized}=S) ->
    [silence_local(Target) || swarm_privileges:has(on_air,swarm_privileges:promised(Author))],
    {noreply,S};
handle_cast({automatic_response_time,Ms,Revision},S) ->
    {noreply,ba_response_setting:apply_adjustment(Ms,Revision,S)};
handle_cast(_,S) -> {noreply,S}.

%% Selecting Automatic again is a fresh calibration, even at the same budget: news.
gossip_topic(<<"response_setting">>) -> {response_setting,report,infinity,fun response_setting/1};
%% The emergency stop. Separate keys keep a later selective stop from superseding one for all.
gossip_topic(<<"silence:",Target/binary>>) when Target=:= <<"all">>;Target=:= <<"microphones">>;Target=:= <<"broadcasts">> ->
    {silence,alarm,10000,fun(true) -> ok end};
gossip_topic(<<"wish:response_setting">>) -> {wish,promise,infinity,fun response_wish/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{author := Author,topic := <<"silence:",Target/binary>>}}) -> session({silence,Author,Target});
gossip_event({delivered,#{topic := <<"response_setting">>}}) -> session(gossip_changed);
gossip_event(_) -> ok.
session(Event) -> gen_server:cast(swarm_scope:ref(swarm_membership),Event).

response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto}=V) when map_size(V)=:=2,is_boolean(Auto) ->
    ok=ba_response_setting:valid(Ms);
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto,<<"margin">> := Margin}=V) when map_size(V)=:=3,is_boolean(Auto) ->
    ok=ba_response_setting:valid(Ms),
    ok=ba_response_setting:valid_margin(Margin).

response_wish(#{<<"selection">> := Choice}=V) when map_size(V)=:=1 -> ok=ba_response_setting:valid_selection(Choice);
response_wish(#{<<"response_ms">> := Ms}=V) when map_size(V)=:=1 -> ok=ba_response_setting:valid(Ms).
