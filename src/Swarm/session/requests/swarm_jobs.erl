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
-export([max_devices/0,info/1,start_link/0,start/1,start/2,share/3,stop/1,list/0,held/1,setup/3,contacts/0,gossip_topic/1,gossip_event/1]).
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
%% The asker and its workers.
max_devices() -> ?MAX_WORKERS+1.

%% In the parent Session: create a job and invite up to Workers Devices, taken
%% from those this Device is linked to or knows a way to. No list of the
%% Session is needed, and who joins is their choice.
start(Workers) -> start(Workers,none).
%% The objective is what the members are to do: #{task, settings}. It is said in
%% the job, so a member has it as soon as it joins and asks nobody.
start(Workers,Objective) when is_integer(Workers),Workers>0,Workers=<?MAX_WORKERS ->
    case swarm_membership:status() of
        #{state := authorized,id := Self,grant_holders := Holders} ->
            case is_open(Objective) orelse lists:member(Self,Holders) of
                true -> create(Self,Workers,Objective,candidates(Self));
                false -> {error,<<"Only a Device that can give rights here may start a job.">>}
            end;
        _ -> {error,<<"Join a Session first.">>}
    end;
start(_,_) -> {error,<<"A job has 1 to 16 workers.">>}.
stop(Job) -> gen_server:call(ref(),{stop,Job}).
held(Job) -> gen_server:call(ref(),{held,Job}).
%% This Device's jobs: its role in each, and how many of a job's Devices it is
%% linked to.
list() ->
    {ok,[#{job => Job,role => Role,task => Task,members => Members,
           linked => length(swarm_scope:run(Job,fun swarm_direct_path:connected/0))}
         || {Job,Role,Task,Members} <- gen_server:call(ref(),list)]}.

%% What a task needs to know about a job this Device is in.
info(Job) -> of_job(info,Job).

%% The Devices that fall to Member, at most Max of them. Nobody divides or
%% agrees: each Device goes to the member with the highest hash of the pair, so a
%% member joining or leaving moves only its own share.
share(Member,Members,{Devices,Max}) ->
    All=lists:usort([Member|Members]),
    lists:sublist([D || D <- Devices,element(2,lists:max([{erlang:phash2({M,D},1 bsl 32),M} || M <- All]))=:=Member],Max).
ref() -> swarm_device_scope:ref(?MODULE).

create(_,_,_,[]) -> {error,<<"There is no other Device to invite.">>};
create(Self,Workers,Objective,Candidates) ->
    {Invitees,Spare}=lists:split(min(Workers,length(Candidates)),Candidates),
    Parent=swarm_scope:current(),
    {ok,Own}=swarm_membership:invite(null),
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
            [swarm_scope:run(Job,fun() -> swarm_gossip:promise(<<"job_objective">>,Objective) end) || Objective=/=none],
            ok=gen_server:call(ref(),{ready,Job,Link,Objective}),
            {ok,#{job => Job,invited => Invitees}};
        _ -> gen_server:call(ref(),{drop,Job}),ask(#{<<"method">> => <<"close_session">>,<<"session">> => Tab}),
             {error,<<"Could not create the job.">>}
    end.
candidates(Self) ->
    Known=lists:usort(swarm_direct_path:connected()++swarm_gossip_heard:indirect(2*?MAX_WORKERS))--[Self],
    [D || {_,D} <- lists:sort([{rand:uniform(),D} || D <- Known])].
%% A product may open a task to Devices without the right to give rights: each
%% member then decides by its own rule, Module:admit(Task, Asker), such as what it
%% currently permits. A product names its tasks in the application setting
%% job_tasks, Task => Module; it holds for every Device in the VM.
tasks() -> application:get_env(ba_device,job_tasks,#{}).
is_open(#{<<"task">> := Task}) -> is_map_key(Task,tasks());
is_open(_) -> false.
admits(#{<<"task">> := Task},Author) ->
    case tasks() of
        #{Task := Module} -> Module:admit(Task,Author);
        _ -> false
    end;
admits(_,Author) -> from_holder(Author).
%% Only the Device named is told, and of an open task which one it is.
invite(Job,#{parent := Parent,link := Link,members := Members}=Held,Devices) ->
    swarm_scope:run(Parent,fun() ->
        Task=case Held of #{task := T} -> #{<<"task">> => T};_ -> #{} end,
        Open=case is_open(Task) of true -> Task;false -> #{} end,
        [swarm_gossip:observe(Device,<<"job_invite">>,Open#{<<"link">> => Link,<<"members">> => Members}) || Device <- Devices] end),
    Job.

ask(Command) -> swarm_tabs:request(Command).

%% ---- Records -----------------------------------------------------------------------------
%% All straight to one Device of the parent Session, and kept by nobody.
gossip_topic(<<"job_invite">>) ->
    {job_invite,addressed,?INVITE_MS,fun(#{<<"link">> := L,<<"members">> := M}=V)
        when is_binary(L),byte_size(L)=<2048,is_list(M),length(M)=<?MAX_WORKERS+1 ->
        true=lists:all(fun(D) -> swarm_hex:valid(D,64) end,M),
        case maps:without([<<"link">>,<<"members">>],V) of
            Rest when map_size(Rest)=:=0 -> ok;
            #{<<"task">> := T}=Rest when map_size(Rest)=:=1,is_binary(T),byte_size(T)=<32 -> ok
        end end};
gossip_topic(<<"job_accept">>) ->
    {job_accept,addressed,?INVITE_MS,fun(#{<<"job">> := J}=V) when map_size(V)=:=1 -> true=swarm_hex:valid(J,32),ok end};
gossip_topic(<<"job_setup">>) ->
    {job_setup,addressed,?INVITE_MS,fun(#{<<"job">> := J,<<"search">> := Q,<<"setup">> := P,<<"proof">> := M}=V)
        when map_size(V)=:=4,is_binary(Q),byte_size(Q)=<32,is_map(P) -> true=swarm_hex:valid(J,32),true=swarm_hex:valid(M,64),ok end};
gossip_topic(<<"job_objective">>) ->
    {job_objective,promise,?MAX_LIFE_S*1000,fun(#{<<"task">> := T,<<"settings">> := S}=V)
        when map_size(V)=:=2,is_binary(T),byte_size(T)=<32,is_map(S) -> ok end};
gossip_topic(<<"job_member">>) ->
    {job_member,promise,?LEASE_MS,fun(#{<<"beat">> := N}=V) when map_size(V)=:=1,is_integer(N) -> ok end};
gossip_topic(<<"job_lease">>) ->
    {job_lease,promise,?LEASE_MS,fun(#{<<"beat">> := N,<<"end">> := E}=V) when map_size(V)=:=2,is_integer(N),is_boolean(E) -> ok end};
gossip_topic(_) -> undefined.

%% An invitation only from a Device that can give rights where it arrives (the
%% authority a Watch already asks for), or to a task this Device admits by its own
%% rule. A lease only from a holder in the job, where its asker is one. A setup
%% only from a Device that holds the job's link.
gossip_event({delivered,#{author := Author,topic := <<"job_invite">>,value := #{<<"link">> := Link,<<"members">> := Members}=V}}) ->
    case swarm_load:busy() of
        false -> Parent=swarm_scope:current(),
                 _=swarm_scope:spawn(fun() ->
                     admits(V,Author) andalso join(Parent,Author,Members,Link,maps:with([<<"task">>],V)) end),ok;
        true -> ok
    end;
gossip_event({delivered,#{author := Author,topic := <<"job_accept">>,value := #{<<"job">> := Job}}}) ->
    gen_server:cast(ref(),{accepted,Job,Author});
gossip_event({delivered,#{author := Author,topic := <<"job_setup">>,
                          value := #{<<"job">> := Job,<<"search">> := Search,<<"setup">> := Setup,<<"proof">> := Proof}}}) ->
    gen_server:cast(ref(),{setup,Job,{Author,Search,Setup,Proof},?SETUP_TRIES});
gossip_event({delivered,#{author := Author,topic := <<"job_objective">>,value := Objective}}) ->
    %% Taken only from the Device that invited this one (below): it may arrive
    %% before the job's own record of who can give rights there.
    gen_server:cast(ref(),{objective,swarm_scope:current(),Author,Objective});
%% Only a member can say this: it takes the job's link to speak here.
gossip_event({delivered,#{author := Author,topic := <<"job_member">>}}) ->
    gen_server:cast(ref(),{member,swarm_scope:current(),Author});
gossip_event({delivered,#{author := Author,topic := <<"job_lease">>,value := #{<<"end">> := End}}}) ->
    case from_holder(Author) of
        true -> gen_server:cast(ref(),{lease,swarm_scope:current(),End});
        false -> ok
    end;
gossip_event(_) -> ok.
from_holder(Author) ->
    case swarm_membership:status() of
        #{id := Self,grant_holders := Holders} when Author=/=Self -> lists:member(Author,Holders);
        _ -> false
    end.
%% In the job: false while it is not running yet.
give(Link,Job,{Author,Search,Setup,Proof}) ->
    swarm_scope:run(Job,fun() ->
        case swarm_scope:whereis(swarm_direct_path) of
            undefined -> false;
            _ -> Proof=:=proof(Link,Job,Author,swarm_authentication:device_id())
                     andalso not swarm_exclusions:neighbour_blocked(Author)
                     andalso deliver(Author,Search,Setup),
                 true
        end
    end).
deliver(Author,<<>>,Setup) -> swarm_direct_path:setup(Author,Setup),true;
deliver(Author,Search,Setup) -> gen_server:cast(swarm_scope:ref(swarm_membership),{neighbour_callback,Author,Search,Setup}),true.

%% ---- What a job Session asks, from inside it ----------------------------------------------
%% A link setup for Peer goes through the parent; false in an ordinary Session.
setup(Peer,Setup,Search) ->
    case route(swarm_scope:current()) of
        {Parent,Link} ->
            Job=swarm_scope:current(),
            Value=#{<<"job">> => Job,<<"search">> => case Search of none -> <<>>;_ -> Search end,<<"setup">> => Setup,
                    <<"proof">> => proof(Link,Job,swarm_authentication:device_id(),Peer)},
            swarm_scope:run(Parent,fun() -> swarm_gossip:observe(Peer,<<"job_setup">>,Value) end),
            true;
        none -> false
    end.
%% Only the job's members can make it, and only for this sender and receiver.
proof(Link,Job,From,To) -> binary:encode_hex(crypto:mac(hmac,sha256,Link,[Job,From,To])).
%% Whom to contact: the asker is first and waits; the others are told who else
%% was asked. None in an ordinary Session, which asks Reception.
contacts() -> of_job(contacts,swarm_scope:current()).
route(Job) -> of_job(route,Job).
%% Nothing is a job outside a Session, or where no job manager runs.
of_job(_,undefined) -> none;
of_job(What,Job) ->
    case swarm_device_scope:where(?MODULE) of
        undefined -> none;
        _ -> gen_server:call(ref(),{What,Job})
    end.
%% Only a system link that ends within the longest life is a job's.
join(Parent,Asker,Members,Link,Admitted) ->
    {_,#{<<"session">> := Job,<<"expires">> := Expires}}=swarm_invitation:parse_invitation(Link),
    true=Expires=<erlang:system_time(second)+?MAX_LIFE_S+?SKEW_S,
    %% Said also for an invitation heard again: the first answer may be lost.
    swarm_gossip:observe(Asker,<<"job_accept">>,#{<<"job">> => Job}),
    case held(Job) of
        true -> ok;
        false ->
            %% Held before joining, so a job that never answers still lapses.
            Only=case Admitted of #{<<"task">> := T} -> #{only => T};_ -> #{} end,
            ok=gen_server:call(ref(),{hold,Job,Only#{role => worker,parent => Parent,asker => Asker,
                                                      members => lists:usort([Asker|Members]),link => Link,expires => Expires}}),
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
    Open=[Id || #{id := Id} <- swarm_tabs:all_tabs()],
    [swarm_tabs:discard(Job) || Job <- swarm_device_store:temporary(),not lists:member(Job,Open)],
    [self() ! {return,Link} || #{link := Link} <- maps:values(Jobs)],
    {ok,save(Jobs)}.
handle_call({hold,Job,Held},_,Jobs) ->
    {reply,ok,save(Jobs#{Job => arm(Job,Held#{beat => 0})})};
handle_call({info,Job},_,Jobs) ->
    Info=case Jobs of
        #{Job := #{role := Role,parent := Parent}=Held} ->
            %% The asker hands out no steps and takes no share.
            Present=alive(Held,erlang:monotonic_time(millisecond)),
            Workers=case Role of
                asker -> Present;
                _ -> lists:usort([swarm_authentication:device_id()|Present])--[maps:get(asker,Held,none)]
            end,
            #{role => Role,parent => Parent,workers => Workers,
              task => maps:get(task,Held,null),settings => maps:get(settings,Held,#{})};
        _ -> none
    end,
    {reply,Info,Jobs};
handle_call({held,Job},_,Jobs) -> {reply,is_map_key(Job,Jobs),Jobs};
handle_call({ready,Job,Link,Objective},_,Jobs) ->
    #{Job := #{members := [_|Invitees]}=Held}=Jobs,
    Ready=case Objective of none -> Held#{link => Link};#{<<"task">> := T} -> Held#{link => Link,task => T} end,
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
handle_call(list,_,Jobs) ->
    Now=erlang:monotonic_time(millisecond),
    {reply,[{Job,Role,maps:get(task,Held,null),1+length(alive(Held,Now))} || {Job,#{role := Role}=Held} <- maps:to_list(Jobs)],Jobs}.
handle_cast({lease,Job,End},Jobs) ->
    case Jobs of
        #{Job := #{role := worker}=Held} when End -> {noreply,close(Job,Held,Jobs)};
        #{Job := #{role := worker}=Held} ->
            Beat=maps:get(beat,Held)+1,present(Job,Beat),
            {noreply,Jobs#{Job := arm(Job,Held#{beat := Beat})}};
        _ -> {noreply,Jobs}
    end;
handle_cast({setup,Job,Setup,Tries},Jobs) -> {noreply,hand_over(Job,Setup,Tries,Jobs)};
%% A member says it is here as soon as it knows what for.
handle_cast({objective,Job,Asker,#{<<"task">> := Task,<<"settings">> := Settings}},Jobs) ->
    case Jobs of
        %% Admitted to one task, it takes no other.
        #{Job := #{role := worker,asker := Asker}=Held} when map_get(only,Held)=:=Task; not is_map_key(only,Held) ->
            present(Job,0),
            {noreply,Jobs#{Job := seen(Asker,Held#{task => Task,settings => Settings})}};
        _ -> {noreply,Jobs}
    end;
handle_cast({member,Job,Device},Jobs) ->
    case Jobs of
        #{Job := Held} -> {noreply,Jobs#{Job := seen(Device,Held)}};
        _ -> {noreply,Jobs}
    end;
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
    _=swarm_scope:spawn(fun() -> enter(Link) end),
    {noreply,Jobs};
handle_info(_,Jobs) -> {noreply,Jobs}.
hand_over(Job,Setup,Tries,Jobs) ->
    Given=case Jobs of #{Job := #{link := Link}} -> give(Link,Job,Setup);_ -> false end,
    [erlang:send_after(?SETUP_RETRY_MS,self(),{setup,Job,Setup,Tries-1}) || not Given,Tries>1],
    Jobs.
present(Job,N) -> swarm_scope:run(Job,fun() -> swarm_gossip:promise(<<"job_member">>,#{<<"beat">> => N}) end).
seen(Device,Held) -> Held#{seen => (maps:get(seen,Held,#{}))#{Device => erlang:monotonic_time(millisecond)}}.
%% The other members heard within a lease.
alive(Held,Now) -> [D || {D,At} <- maps:to_list(maps:get(seen,Held,#{})),Now-At=<?LEASE_MS].
beat(Job,N,End) ->
    swarm_scope:run(Job,fun() -> swarm_gossip:promise(<<"job_lease">>,#{<<"beat">> => N,<<"end">> => End}) end).
%% The asker renews; everyone else waits for the lease. Nothing outlasts the
%% expiry: a timer that reaches it finds the job over.
arm(Job,#{role := Role}=Held) ->
    arm(Job,Held,case Role of asker -> ?RENEW_MS;_ -> ?LEASE_MS end).
arm(Job,Held,Ms) ->
    case Held of #{timer := Old} -> _=erlang:cancel_timer(Old);_ -> ok end,
    Left=max(0,maps:get(expires,Held)*1000-erlang:system_time(millisecond)),
    Held#{timer => erlang:start_timer(min(Ms,Left),self(),{job,Job})}.
%% Leaving takes a moment, so it runs aside. Closing a system Session removes
%% everything it left (swarm_tabs).
close(Job,#{timer := Timer},Jobs) ->
    _=erlang:cancel_timer(Timer),
    _=swarm_scope:spawn(fun() -> ask(#{<<"method">> => <<"close_session">>,<<"session">> => Job}) end),
    save(maps:remove(Job,Jobs)).
save(Jobs) ->
    ok=swarm_settings:put(jobs,maps:filtermap(fun(_,#{role := worker}=Held) -> {true,maps:with([link,expires,parent,members,asker,only],Held)};
                                                 (_,_) -> false end,Jobs)),
    Jobs.
