%% Reads of one Device's private state, and every Device's approvals. A read
%% is a `request:<id>` record addressed to the Device that answers it
%% (ba_gossip): its author's signature and join certificate are checked with
%% the record. Everything else between Devices is gossip everyone keeps
%% (wishes, answers, kicks, playback). Here, for every requester alike:
%%
%%   1. valid/1:      the payload has exactly the fields of its kind (also the
%%                    record's own check, so nothing invalid is kept).
%%   2. deliver/3:    one-shot actions must be recent enough; then the one
%%                    module that executes the kind receives it (executor/1).
%%   3. approve/2,3:  the executor asks this Device's user. Always approves
%%                    automatically, Ask leaves the request for the user, No
%%                    refuses. The executor acts only on an approved request.
%%
%% Privileges are conventions the sender keeps, not checked here (PLAN 4d).
-module(ba_requests).
-export([valid/1,deliver/3,approve/2,approve/3]).

%% A read of private state, answered in blocks (ba_reads).
valid(#{<<"kind">> := <<"read">>,<<"id">> := Id}=P) ->
    true=ba_hex:valid(Id,32),ok=ba_reads:valid(maps:without([<<"kind">>,<<"id">>],P)).

%% A read addressed to this Device; Revision is when it was signed. A read
%% nobody waits for any more (10 s) is not answered.
deliver(Author,#{<<"kind">> := <<"read">>}=Payload,Revision) ->
    Age=abs(erlang:system_time(millisecond)-Revision),
    case Age =< 10000 of
        true -> ba_reads:execute(Author,Payload,#{peer => Author,deadline => erlang:monotonic_time(millisecond)+max(0,30000-Age)});
        false -> ok
    end.

%% Every approval uses the same serialized Device settings owner.
approve(Use,Requester) ->
    try ba_device_config:request(Use,Requester)
    catch exit:_ -> {error,consent_required} end.

approve(Use,Requester,Action) ->
    try ba_device_config:request_action(Use,Requester,Action)
    catch exit:_ -> {error,consent_required} end.
