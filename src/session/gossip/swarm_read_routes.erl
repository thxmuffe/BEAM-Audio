%% Return routes and duplicate suppression for verified incoming reads. The gossip owner holds
%% undefined while idle, otherwise one private table and one timer reference.
-module(swarm_read_routes).
-export([accept/5,lookup/3,expire/3,close/1]).

%% For this topic the lifetime is fixed, so ordering by expiry also orders
%% signed revisions. Keep the first incoming hop for equal revisions.
accept(undefined,Key,Until,Via,Id) ->
    Table=ets:new(?MODULE,[private,set]),
    Delay=max(0,Until-erlang:system_time(millisecond)),
    accept(arm(Table,Delay),Key,Until,Via,Id);
accept({Table,_}=Routes,{A,C,Topic}=Key,Until,Via,Id) ->
    case ets:lookup(Table,Key) of
        [{_,Old,_}] when Old>=Until -> duplicate;
        Previous ->
            %% Only a verified ID mismatch permits legacy addressed delivery.
            %% Keep its alias separate from ordinary request keys.
            case Previous of
                [{_,_,{legacy,OldId}}] -> ets:delete(Table,{legacy,A,C,OldId});
                _ -> ok
            end,
            case Topic of
                <<"request:",Id/binary>> -> ets:insert(Table,{Key,Until,Via});
                _ -> ets:insert(Table,[{Key,Until,{legacy,Id}},{{legacy,A,C,Id},Until,Topic}])
            end,
            {accepted,Routes}
    end.

lookup(undefined,_,_) -> missing;
lookup({Table,_},{A,C,<<"request:",Id/binary>>}=Key,Now) ->
    case ets:lookup(Table,Key) of
        [{_,Until,Via}] when Until>Now,is_binary(Via) -> {ok,Via};
        [] ->
            case ets:lookup(Table,{legacy,A,C,Id}) of
                [{_,Until,_}] when Until>Now -> legacy;
                _ -> missing
            end;
        _ -> missing
    end.

arm(Table,Delay) -> {Table,erlang:start_timer(Delay,self(),expire_read_routes)}.

%% Lookup enforces expiry even if this message waits in a busy mailbox.
expire({Table,Ref},Ref,Now) ->
    ets:select_delete(Table,[{{'_', '$1', '_'},[{'=<','$1',Now}],[true]}]),
    case ets:info(Table,size) of
        0 -> ets:delete(Table),undefined;
        _ -> arm(Table,5000)
    end;
expire(Routes,_,_) -> Routes.

close(undefined) -> ok;
close({Table,Ref}) -> erlang:cancel_timer(Ref),ets:delete(Table),ok.
