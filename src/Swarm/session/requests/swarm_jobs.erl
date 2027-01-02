%% Job Sessions (docs/PLAN.md, "Cheap Sessions"): a temporary Session beside the
%% one its asker is in, for work shared among a few Devices. The asker invites
%% them and renews a lease inside the job; a member leaves when the job ends or
%% the lease lapses, and forgets the Session. It is an ordinary Session with a
%% system link: shown to nobody, and dead at the expiry written in the link.
%% A member keeps the link, so it returns after a restart.
%%
%% Joining is quiet: only the chosen Devices are told, each straight; the job has
%% no name, audio, chat or clock, and is not advertised at Reception. Its links
%% are set up through the parent Session, which can already reach each member.
-module(swarm_jobs).
-behaviour(gen_server).
-behaviour(swarm_gossip_owners).
-export([start_link/0,start/1,stop/1,list/0,held/1,setup/3,contacts/0,gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

-define(INVITE_MS,30000).
-define(RENEW_MS,10000).
-define(LEASE_MS,30000).
%% How long the end of a job has to travel before its asker leaves.
-define(END_MS,1000).
-define(MAX_WORKERS,16).
%% A Device too loaded to join says nothing; the asker then asks another.
-define(ANSWER_MS,1500).
-define(ASK_ROUNDS,3).
%% A setup may arrive before the job runs here: it is tried again for this long.
-define(SETUP_RETRY_MS,250).
-define(SETUP_TRIES,20).
%% A system Session's longest life, in seconds, and the clock difference allowed.
-define(MAX_LIFE_S,1800).
-define(SKEW_S,60).

start_link() -> swarm_device_scope:start_link(?MODULE).

%% In the parent Session: create a job and invite up to Workers Devices, taken
%% from those this Device is linked to or knows a way to. No list of the
%% Session is needed, and who joins is their choice.
start(Workers) when is_integer(Workers),Workers>0,Workers=<?MAX_WORKERS ->
    case swarm_session:status() of
        #{state := authorized,id := Self,grant_holders := Holders} ->
            case lists:member(Self,Holders) of
                true -> create(Self,Workers,candidates(Self));
                false -> {error,<<"Only a Device that can give rights here may start a job.">>}
            end;
        _ -> {error,<<"Join a Session first.">>}
    end;
start(_) -> {error,<<"A job has 1 to 16 workers.">>}.
stop(Job) -> gen_server:call(ref(),{stop,Job}).
held(Job) -> gen_server:call(ref(),{held,Job}).
%% This Device's jobs: its role in each, and how many of a job's Devices it is
%% linked to.
list() ->
    {ok,[#{job => Job,role => Role,
           linked => length(swarm_session_scope:run(Job,fun swarm_direct_path:connected/0))}
         || {Job,Role} <- gen_server:call(ref(),list)]}.
ref() -> swarm_device_scope:ref(?MODULE).

create(_,_,[]) -> {error,<<"There is no other Device to invite.">>};
create(Self,Workers,Candidates) ->
    {Invitees,Spare}=lists:split(min(Workers,length(Candidates)),Candidates),
    Parent=swarm_session_scope:current(),
    {ok,Own}=swarm_session:invite(null),
    {_,#{<<"receptions">> := Receptions}}=swarm_invitation:parse_invitation(Own),
    Seed=swarm_hex:random(16),Expires=erlang:system_time(second)+?MAX_LIFE_S,
    Nonce=swarm_invitation:system_nonce(Seed,Expires),
    Job=swarm_invitation:session_id(Self,Nonce),
    #{session_id := Tab}=ask(#{<<"method">> => <<"new_session">>,<<"system">> => true}),
    %% Held first: the job asks for its contacts as soon as it starts.
    ok=gen_server:call(ref(),{hold,Job,#{role => asker,parent => Parent,members => [Self|Invitees],
                                          spare => Spare,wanted => length(Invitees),accepted => [],expires => Expires}}),
    case ask(#{<<"method">> => <<"create_session">>,<<"session">> => Tab,<<"name">> => <<"job">>,<<"receptions">> => Receptions,
               <<"nonce">> => Nonce,<<"seed">> => Seed,<<"expires">> => Expires}) of
        #{<<"error">> := null,session_id := Job} ->
            #{<<"result">> := Link}=ask(#{<<"method">> => <<"invitation">>,<<"session">> => Job}),
            ok=gen_server:call(ref(),{ready,Job,Link}),
            {ok,#{job => Job,invited => Invitees}};
        _ -> gen_server:call(ref(),{drop,Job}),ask(#{<<"method">> => <<"close_session">>,<<"session">> => Tab}),
             {error,<<"Could not create the job.">>}
    end.
candidates(Self) ->
    Known=lists:usort(swarm_direct_path:connected()++swarm_gossip_heard:indirect(2*?MAX_WORKERS))--[Self],
    [D || {_,D} <- lists:sort([{rand:uniform(),D} || D <- Known])].
%% Only the Device named is told.
invite(Job,#{parent := Parent,link := Link,members := Members},Devices) ->
    swarm_session_scope:run(Parent,fun() ->
        [swarm_gossip:observe(Device,<<"job_invite">>,#{<<"link">> => Link,<<"members">> => Members}) || Device <- Devices] end),
    Job.

ask(Command) -> swarm_sessions:request(Command).

%% ---- Records -----------------------------------------------------------------------------
%% All straight to one Device of the parent Session, and kept by nobody.
gossip_topic(<<"job_invite">>) ->
    {job_invite,addressed,?INVITE_MS,fun(#{<<"link">> := L,<<"members">> := M}=V)
        when map_size(V)=:=2,is_binary(L),byte_size(L)=<2048,is_list(M),length(M)=<?MAX_WORKERS+1 ->
        true=lists:all(fun(D) -> swarm_hex:valid(D,64) end,M),ok end};
gossip_topic(<<"job_accept">>) ->
    {job_accept,addressed,?INVITE_MS,fun(#{<<"job">> := J}=V) when map_size(V)=:=1 -> true=swarm_hex:valid(J,32),ok end};
gossip_topic(<<"job_setup">>) ->
    {job_setup,addressed,?INVITE_MS,fun(#{<<"job">> := J,<<"search">> := Q,<<"setup">> := P,<<"proof">> := M}=V)
        when map_size(V)=:=4,is_binary(Q),byte_size(Q)=<32,is_map(P) -> true=swarm_hex:valid(J,32),true=swarm_hex:valid(M,64),ok end};
gossip_topic(<<"job_lease">>) ->
    {job_lease,promise,?LEASE_MS,fun(#{<<"beat">> := N,<<"end">> := E}=V) when map_size(V)=:=2,is_integer(N),is_boolean(E) -> ok end};
gossip_topic(_) -> undefined.

%% An invitation and a lease only from a Device that can give rights where they
%% arrive: the authority a Watch already asks for. A setup only from a Device
%% that holds the job's link.
gossip_event({delivered,#{author := Author,topic := <<"job_invite">>,value := #{<<"link">> := Link,<<"members">> := Members}}}) ->
    case from_holder(Author) andalso not swarm_load:busy() of
        true -> Parent=swarm_session_scope:current(),
                _=swarm_session_scope:spawn(fun() -> join(Parent,Author,Members,Link) end),ok;
        false -> ok
    end;
gossip_event({delivered,#{author := Author,topic := <<"job_accept">>,value := #{<<"job">> := Job}}}) ->
    gen_server:cast(ref(),{accepted,Job,Author});
gossip_event({delivered,#{author := Author,topic := <<"job_setup">>,
                          value := #{<<"job">> := Job,<<"search">> := Search,<<"setup">> := Setup,<<"proof">> := Proof}}}) ->
    gen_server:cast(ref(),{setup,Job,{Author,Search,Setup,Proof},?SETUP_TRIES});
gossip_event({delivered,#{author := Author,topic := <<"job_lease">>,value := #{<<"end">> := End}}}) ->
    case from_holder(Author) of
        true -> gen_server:cast(ref(),{lease,swarm_session_scope:current(),End});
        false -> ok
    end;
gossip_event(_) -> ok.
from_holder(Author) ->
    case swarm_session:status() of
        #{id := Self,grant_holders := Holders} when Author=/=Self -> lists:member(Author,Holders);
        _ -> false
    end.
%% In the job: false while it is not running yet.
give(Link,Job,{Author,Search,Setup,Proof}) ->
    swarm_session_scope:run(Job,fun() ->
        case swarm_session_scope:whereis(swarm_direct_path) of
            undefined -> false;
            _ -> Proof=:=proof(Link,Job,Author,swarm_authentication:device_id())
                     andalso not swarm_exclusions:neighbour_blocked(Author)
                     andalso deliver(Author,Search,Setup),
                 true
        end
    end).
deliver(Author,<<>>,Setup) -> swarm_direct_path:setup(Author,Setup),true;
deliver(Author,Search,Setup) -> gen_server:cast(swarm_session_scope:ref(swarm_session),{neighbour_callback,Author,Search,Setup}),true.

%% ---- What a job Session asks, from inside it ----------------------------------------------
%% A link setup for Peer goes through the parent; false in an ordinary Session.
setup(Peer,Setup,Search) ->
    case route(swarm_session_scope:current()) of
        {Parent,Link} ->
            Job=swarm_session_scope:current(),
            Value=#{<<"job">> => Job,<<"search">> => case Search of none -> <<>>;_ -> Search end,<<"setup">> => Setup,
                    <<"proof">> => proof(Link,Job,swarm_authentication:device_id(),Peer)},
            swarm_session_scope:run(Parent,fun() -> swarm_gossip:observe(Peer,<<"job_setup">>,Value) end),
            true;
        none -> false
    end.
%% Only the job's members can make it, and only for this sender and receiver.
proof(Link,Job,From,To) -> binary:encode_hex(crypto:mac(hmac,sha256,Link,[Job,From,To])).
%% Whom to contact: the asker is first and waits; the others are told who else
%% was asked. None in an ordinary Session, which asks Reception.
contacts() -> of_job(contacts,swarm_session_scope:current()).
route(Job) -> of_job(route,Job).
%% Nothing is a job outside a Session, or where no job manager runs.
of_job(_,undefined) -> none;
of_job(What,Job) ->
    case swarm_device_scope:where(?MODULE) of
        undefined -> none;
        _ -> gen_server:call(ref(),{What,Job})
    end.
%% Only a system link that ends within the longest life is a job's.
join(Parent,Asker,Members,Link) ->
    {_,#{<<"session">> := Job,<<"expires">> := Expires}}=swarm_invitation:parse_invitation(Link),
    true=Expires=<erlang:system_time(second)+?MAX_LIFE_S+?SKEW_S,
    %% Said also for an invitation heard again: the first answer may be lost.
    swarm_gossip:observe(Asker,<<"job_accept">>,#{<<"job">> => Job}),
    case held(Job) of
        true -> ok;
        false ->
            %% Held before joining, so a job that never answers still lapses.
            ok=gen_server:call(ref(),{hold,Job,#{role => worker,parent => Parent,members => lists:usort([Asker|Members]),
                                                  link => Link,expires => Expires}}),
            enter(Link)
    end.
enter(Link) ->
    #{session_id := Tab}=ask(#{<<"method">> => <<"new_session">>,<<"system">> => true}),
    case ask(#{<<"method">> => <<"join_session">>,<<"session">> => Tab,<<"invitation">> => Link}) of
        #{<<"error">> := null} -> ok;
        _ -> ask(#{<<"method">> => <<"close_session">>,<<"session">> => Tab}),ok
    end.

%% ---- The jobs this Device holds ----------------------------------------------------------
%% Jobs this Device works in are kept in settings with their links, so that it
%% returns to them after a restart, and they lapse or expire if they are over.
%% A job it asked for is not resumed: the asking ended with the process.
init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    Now=erlang:system_time(second),
    Jobs=maps:from_list([{Job,arm(Job,Held#{role => worker,beat => 0})}
                         || {Job,#{expires := E}=Held} <- maps:to_list(swarm_settings:get(jobs,#{})),E>Now]),
    %% Whatever a job left behind goes first, also of one that is returned to.
    Open=[Id || #{id := Id} <- swarm_sessions:all_tabs()],
    [swarm_sessions:discard(Job) || Job <- swarm_device_store:temporary(),not lists:member(Job,Open)],
    [self() ! {return,Link} || #{link := Link} <- maps:values(Jobs)],
    {ok,save(Jobs)}.
handle_call({hold,Job,Held},_,Jobs) ->
    {reply,ok,save(Jobs#{Job => arm(Job,Held#{beat => 0})})};
handle_call({held,Job},_,Jobs) -> {reply,is_map_key(Job,Jobs),Jobs};
handle_call({ready,Job,Link},_,Jobs) ->
    #{Job := #{members := [_|Invitees]}=Held}=Jobs,Ready=Held#{link => Link},
    invite(Job,Ready,Invitees),
    erlang:send_after(?ANSWER_MS,self(),{ask_more,Job,?ASK_ROUNDS}),
    {reply,ok,Jobs#{Job := Ready}};
handle_call({drop,Job},_,Jobs) ->
    case Jobs of
        #{Job := #{timer := Timer}} -> _=erlang:cancel_timer(Timer),{reply,ok,save(maps:remove(Job,Jobs))};
        _ -> {reply,ok,Jobs}
    end;
handle_call({route,Job},_,Jobs) ->
    {reply,case Jobs of #{Job := #{parent := P,link := L}} -> {P,L};_ -> none end,Jobs};
handle_call({contacts,Job},_,Jobs) ->
    {reply,case Jobs of
        #{Job := #{role := worker,members := M}} -> {ok,M};
        #{Job := _} -> {ok,[]};
        _ -> none
    end,Jobs};
handle_call({stop,Job},_,Jobs) ->
    case Jobs of
        #{Job := #{role := asker,beat := Beat}} ->
            beat(Job,Beat+1,true),
            {reply,ok,Jobs#{Job := (arm(Job,maps:get(Job,Jobs),?END_MS))#{role := ending}}};
        _ -> {reply,{error,<<"No job of this Device has that ID.">>},Jobs}
    end;
handle_call(list,_,Jobs) -> {reply,[{Job,Role} || {Job,#{role := Role}} <- maps:to_list(Jobs)],Jobs}.
handle_cast({lease,Job,End},Jobs) ->
    case Jobs of
        #{Job := #{role := worker}=Held} when End -> {noreply,close(Job,Held,Jobs)};
        #{Job := #{role := worker}=Held} -> {noreply,Jobs#{Job := arm(Job,Held)}};
        _ -> {noreply,Jobs}
    end;
handle_cast({setup,Job,Setup,Tries},Jobs) -> {noreply,hand_over(Job,Setup,Tries,Jobs)};
handle_cast({accepted,Job,Device},Jobs) ->
    case Jobs of
        #{Job := #{role := asker,accepted := A,members := M}=Held} ->
            case lists:member(Device,M) of
                true -> {noreply,Jobs#{Job := Held#{accepted := lists:usort([Device|A])}}};
                false -> {noreply,Jobs}
            end;
        _ -> {noreply,Jobs}
    end;
handle_cast(_,Jobs) -> {noreply,Jobs}.
handle_info({timeout,Ref,{job,Job}},Jobs) ->
    case Jobs of
        #{Job := #{role := asker,timer := Ref,beat := Beat,expires := E}=Held} ->
            case E>erlang:system_time(second) of
                true -> beat(Job,Beat+1,false),{noreply,Jobs#{Job := arm(Job,Held#{beat := Beat+1})}};
                false -> {noreply,close(Job,Held,Jobs)}
            end;
        #{Job := #{timer := Ref}=Held} -> {noreply,close(Job,Held,Jobs)};
        _ -> {noreply,Jobs}
    end;
%% Fewer answered than wanted. The silent ones are told once more, in case the
%% invitation was lost, and others are asked in case they are loaded.
handle_info({ask_more,Job,Rounds},Jobs) ->
    case Jobs of
        #{Job := #{role := asker,accepted := A,wanted := W,spare := Spare,members := [_|Told]=M}=Held}
                when length(A)<W,Rounds>0 ->
            {More,Rest}=lists:split(lists:min([W-length(A),length(Spare),?MAX_WORKERS+1-length(M)]),Spare),
            Next=Held#{members := M++More,spare := Rest},
            Again=case Rounds of ?ASK_ROUNDS -> Told--A;_ -> [] end,
            invite(Job,Next,More++Again),
            erlang:send_after(?ANSWER_MS,self(),{ask_more,Job,Rounds-1}),
            {noreply,Jobs#{Job := Next}};
        _ -> {noreply,Jobs}
    end;
handle_info({setup,Job,Setup,Tries},Jobs) -> {noreply,hand_over(Job,Setup,Tries,Jobs)};
handle_info({return,Link},Jobs) ->
    _=swarm_session_scope:spawn(fun() -> enter(Link) end),
    {noreply,Jobs};
handle_info(_,Jobs) -> {noreply,Jobs}.
hand_over(Job,Setup,Tries,Jobs) ->
    Given=case Jobs of #{Job := #{link := Link}} -> give(Link,Job,Setup);_ -> false end,
    [erlang:send_after(?SETUP_RETRY_MS,self(),{setup,Job,Setup,Tries-1}) || not Given,Tries>1],
    Jobs.
beat(Job,N,End) ->
    swarm_session_scope:run(Job,fun() -> swarm_gossip:promise(<<"job_lease">>,#{<<"beat">> => N,<<"end">> => End}) end).
%% The asker renews; everyone else waits for the lease. Nothing outlasts the
%% expiry: a timer that reaches it finds the job over.
arm(Job,#{role := Role}=Held) ->
    arm(Job,Held,case Role of asker -> ?RENEW_MS;_ -> ?LEASE_MS end).
arm(Job,Held,Ms) ->
    case Held of #{timer := Old} -> _=erlang:cancel_timer(Old);_ -> ok end,
    Left=max(0,maps:get(expires,Held)*1000-erlang:system_time(millisecond)),
    Held#{timer => erlang:start_timer(min(Ms,Left),self(),{job,Job})}.
%% Leaving takes a moment, so it runs aside. Closing a system Session removes
%% everything it left (swarm_sessions).
close(Job,#{timer := Timer},Jobs) ->
    _=erlang:cancel_timer(Timer),
    _=swarm_session_scope:spawn(fun() -> ask(#{<<"method">> => <<"close_session">>,<<"session">> => Job}) end),
    save(maps:remove(Job,Jobs)).
save(Jobs) ->
    ok=swarm_settings:put(jobs,maps:filtermap(fun(_,#{role := worker}=Held) -> {true,maps:with([link,expires,parent,members],Held)};
                                                 (_,_) -> false end,Jobs)),
    Jobs.
