%% Reads of one Device's private state, and every Device's approvals. A read
%% is a `request:<id>` record addressed to the Device that answers it
%% (swarm_gossip): its author's signature and join certificate are checked with
%% the record. Everything else between Devices is gossip everyone keeps
%% (wishes, answers, bans, playback). Here, for every requester alike:
%%
%%   1. valid/1:      the payload has exactly the fields of its kind (also the
%%                    record's own check, so nothing invalid is kept).
%%   2. deliver:      one-shot actions must be recent enough; then the one
%%                    module that executes the kind receives it (executor/1).
%%   3. approve/2,3:  the executor asks this Device's user. Always approves
%%                    automatically, Ask leaves the request for the user, No
%%                    refuses. The executor acts only on an approved request.
%%
%% Privileges are conventions the sender keeps, not checked here (PLAN 4d).
-module(swarm_requests).
-behaviour(swarm_gossip_owners).
-export([valid/1,ask/3,answer/4,approve/2,approve/3]).
-export([gossip_topic/1,gossip_event/1,gossip_lane/1]).

%% ---- Gossip records (swarm_gossip_owners), on the lane of what is read ----------------------
%% A read of one Device's private state (swarm_reads), addressed to it.
gossip_topic(<<"request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=swarm_hex:valid(Id,32),
    {request,read,60000,fun valid/1};
%% One block of an answer to a read: never kept, so its lifetime only bounds
%% how late it may arrive.
gossip_topic(<<"answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=swarm_hex:valid(Id,32),true=binary_to_integer(N)<32,
    {answer,addressed,60000,fun block/1};
gossip_topic(_) -> undefined.

block(#{<<"data">> := Data,<<"more">> := More}=V) when map_size(V)=:=2,is_binary(Data),byte_size(Data)=<760,is_boolean(More) -> ok.

gossip_event({delivered,#{author := A,topic := <<"request:",_/binary>>,value := V,revision := R}}) -> deliver(A,V,R);
gossip_event({delivered,#{author := A,topic := <<"answer:",Id:32/binary,":",N/binary>>,value := V}}) ->
    swarm_reads:answered(A,Id,binary_to_integer(N),V);
gossip_event(_) -> ok.

%% A read goes by its subject, a history to the Graph lane. An answer's topic
%% has only the read's ID, and swarm_reads alone knows what that asked.
gossip_lane(#{topic := <<"request:",_/binary>>,value := Read}) -> swarm_reads:lane(Read);
gossip_lane(_) -> swarm_gossip.

%% Read is the read's own fields; Id returns in the answer's topic.
-spec ask(binary(),binary(),map()) -> ok.
ask(Device,Id,Read) ->
    Topic= <<"request:",Id/binary>>,
    swarm_gossip:observe(Device,Topic,Read#{<<"kind">> => <<"read">>,<<"id">> => Id}).
%% One block of the answer.
-spec answer(binary(),binary(),non_neg_integer(),map()) -> ok.
answer(Device,Id,N,Value) -> swarm_gossip:direct(Device,<<"answer:",Id/binary,":",(integer_to_binary(N))/binary>>,Value).

%% A read of private state, answered in blocks (swarm_reads).
valid(#{<<"kind">> := <<"read">>,<<"id">> := Id}=P) ->
    true=swarm_hex:valid(Id,32),ok=swarm_reads:valid(maps:without([<<"kind">>,<<"id">>],P)).

%% A read addressed to this Device; Revision is when it was signed. A read
%% nobody waits for any more (10 s) is not answered.
deliver(Author,#{<<"kind">> := <<"read">>}=Payload,Revision) ->
    Age=abs(erlang:system_time(millisecond)-Revision),
    case Age =< 10000 of
        true -> swarm_reads:execute(Author,Payload,#{peer => Author,deadline => erlang:monotonic_time(millisecond)+max(0,30000-Age)});
        false -> ok
    end.

%% Every approval uses the same serialized Device settings owner.
approve(Use,Requester) ->
    try swarm_device_config:request(Use,Requester)
    catch exit:_ -> {error,consent_required} end.

approve(Use,Requester,Action) ->
    try swarm_device_config:request_action(Use,Requester,Action)
    catch exit:_ -> {error,consent_required} end.
