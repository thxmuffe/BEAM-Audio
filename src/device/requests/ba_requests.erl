%% The one request/approval pipeline. A request is a `request:<id>` record
%% addressed to the Device that would act on it (ba_gossip): its author's
%% signature and join certificate are checked with the record. Here, for every
%% requester alike:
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
-export([valid/1,deliver/3,execute/3,approve/2,approve/3]).

valid(#{<<"kind">> := Kind}=P) ->
    case Kind of
        <<"playback_step">> -> ba_playback_control:validate(P);
        <<"playback_result">> -> ba_playback_control:validate(P);
        %% A grant holder gives (held: true) or takes a privilege (PLAN 4d).
        <<"privilege">> ->
            ba_json:exact(P,[<<"kind">>,<<"privilege">>,<<"held">>]),
            true=ba_privileges:valid([maps:get(<<"privilege">>,P)]),true=is_boolean(maps:get(<<"held">>,P));
        <<"rename_request">> ->
            ba_json:exact(P,[<<"kind">>,<<"name">>]),Name=maps:get(<<"name">>,P),
            true=is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128,
            true=is_list(unicode:characters_to_list(Name));
        <<"response_request">> ->
            case P of
                #{<<"selection">> := Choice} ->
                    ba_json:exact(P,[<<"kind">>,<<"selection">>]),ok=ba_response_time:valid_selection(Choice);
                #{<<"response_ms">> := Ms} ->
                    ba_json:exact(P,[<<"kind">>,<<"response_ms">>]),ok=ba_response_time:valid(Ms)
            end;
        <<"ended">> -> ba_json:exact(P,[<<"kind">>]);
        %% A read of private state, answered in blocks (ba_reads).
        <<"read">> -> true=ba_hex:valid(maps:get(<<"id">>,P),32),ok=ba_reads:valid(maps:without([<<"kind">>,<<"id">>],P))
    end,ok.

%% A request record addressed to this Device; Revision is when it was signed.
deliver(Author,Payload,Revision) ->
    Age=abs(erlang:system_time(millisecond)-Revision),
    case Age =< max_age(Payload) of
        true -> execute(Author,Payload,#{peer => Author,deadline => erlang:monotonic_time(millisecond)+max(0,30000-Age)});
        false -> ok
    end.

%% Every request goes to the module that executes its kind.
execute(Peer,#{<<"kind">> := Kind}=Payload,Context) -> (executor(Kind)):execute(Peer,Payload,Context).
executor(Kind) when Kind=:= <<"playback_step">>;Kind=:= <<"playback_result">> -> ba_playback_control;
executor(<<"read">>) -> ba_reads;
executor(_) -> ba_session.

%% One-shot actions must be fresh: a delayed "next track" would surprise, and a
%% read nobody waits for any more is not answered.
max_age(#{<<"kind">> := <<"playback_step">>}) -> 30000;
max_age(#{<<"kind">> := <<"read">>}) -> 10000;
max_age(_) -> infinity.

%% Every approval uses the same serialized Device settings owner.
approve(Use,Requester) ->
    try ba_device_config:request(Use,Requester)
    catch exit:_ -> {error,consent_required} end.

approve(Use,Requester,Action) ->
    try ba_device_config:request_action(Use,Requester,Action)
    catch exit:_ -> {error,consent_required} end.
