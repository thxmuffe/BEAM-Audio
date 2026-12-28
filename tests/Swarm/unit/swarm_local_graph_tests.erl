-module(swarm_local_graph_tests).
-include_lib("eunit/include/eunit.hrl").

scopes_share_one_owner_without_sharing_values_test() -> with_graph(fun(Graph) ->
    Key=ba_test_section,
    [swarm_session_scope:run(Scope,fun() ->
        ok=swarm_published_state:open(Key),ok=swarm_published_state:publish(Key,Scope)
    end) || Scope <- [<<"one">>,<<"two">>]],
    [swarm_session_scope:run(Scope,fun() ->
        ?assertMatch({ok,#{value := Scope}},swarm_published_state:read(Key))
    end) || Scope <- [<<"one">>,<<"two">>]],
    ?assertEqual(unknown,swarm_published_state:read(Key)),
    ?assertEqual(undefined,ets:whereis(Key)),
    ?assertEqual(Graph,ets:info(swarm_local_graph,owner))
end).

replaced_owner_cannot_overwrite_or_delete_new_values_test() -> with_graph(fun(Graph) ->
    Parent=self(),Key=ba_test_section,
    Old=spawn(fun() ->
        ok=swarm_published_state:open(Key),ok=swarm_published_state:publish(Key,old),
        Parent ! ready,
        receive replace ->
            ok=swarm_published_state:publish(Key,late),Parent ! late
        end
    end),
    receive ready -> ok after 1000 -> error(no_publisher) end,
    ok=swarm_published_state:open(Key),ok=swarm_published_state:publish(Key,new),
    Ref=monitor(process,Old),Old ! replace,
    receive late -> ok after 1000 -> error(no_late_update) end,
    receive {'DOWN',Ref,process,Old,normal} -> ok after 1000 -> error(publisher_alive) end,
    _=sys:get_state(Graph),
    ?assertMatch({ok,#{value := new}},swarm_published_state:read(Key))
end).

snapshot_is_ready_without_owner_calls_and_removed_on_owner_death_test() ->
    with_graph(fun(Graph) ->
        Parent=self(),Session=binary:copy(<<"A">>,32),Peer=binary:copy(<<"C">>,64),
        {Owner,Ref}=spawn_monitor(fun() ->
            ok=swarm_published_state:open(swarm_membership_state),
            Status=#{id => binary:copy(<<"B">>,64),state => authorized,session => Session,neighbours => [Peer],members => []},
            ok=swarm_published_state:publish(swarm_membership_state,#{status => Status}),
            Parent ! ready,
            receive stop -> ok end
        end),
        receive ready -> ok after 1000 -> error(no_snapshot) end,
        label(),
        {ok,First}=ba_device_report:snapshot(),
        ?assertMatch(#{<<"session">> := Session,<<"neighbours">> := [Peer]},First),
        ?assertEqual(swarm_device_label:local(<<"label">>),maps:get(<<"device_name">>,First)),
        %% Reading the ready graph neither samples nor asks its publisher.
        ?assertEqual({ok,First},ba_device_report:snapshot()),
        ?assertEqual({messages,[]},process_info(Owner,messages)),
        %% No sampler, and unrelated attributes do not rebuild this copy.
        _=swarm_published_state:open(ba_test_section),
        ok=swarm_published_state:publish(ba_test_section,unrelated),
        ?assertEqual({ok,First},ba_device_report:snapshot()),
        Owner ! stop,
        receive {'DOWN',Ref,process,Owner,normal} -> ok after 1000 -> error(publisher_alive) end,
        await_removed(Graph,50),
        ?assertEqual(unknown,swarm_published_state:read(swarm_membership_state))
    end).

changed_section_updates_only_its_fields_test() -> with_graph(fun(_) ->
    Device=binary:copy(<<"B">>,64),Session=binary:copy(<<"A">>,32),Peer=binary:copy(<<"C">>,64),
    ok=swarm_published_state:open(swarm_membership_state),
    Status=#{id => Device,state => authorized,session => Session,neighbours => [Peer]},
    ok=swarm_published_state:publish(swarm_membership_state,#{status => Status}),
    ok=swarm_published_state:open(swarm_direct_path_state),
    ok=swarm_published_state:publish(swarm_direct_path_state,#{Peer => #{state => connected,neighbour => true}}),
    label(),
    {ok,First}=ba_device_report:snapshot(),
    ?assertEqual([Peer],maps:get(<<"direct">>,First)),
    ok=swarm_published_state:open(swarm_clock_graph_state),
    Clock=#{<<"synchronized">> => true,<<"ntp_readings">> => 2},
    ok=swarm_published_state:publish(swarm_clock_graph_state,#{clock => Clock}),
    {ok,Next}=ba_device_report:snapshot(),
    ?assertEqual(Clock,maps:get(<<"clock">>,Next)),
    ?assertEqual(maps:without([<<"clock">>,<<"at_us">>],First),maps:without([<<"clock">>,<<"at_us">>],Next)),
    ok=swarm_published_state:publish(swarm_membership_state,#{status => Status#{neighbours := []}}),
    {ok,Removed}=ba_device_report:snapshot(),
    ?assertEqual([],maps:get(<<"neighbours">>,Removed)),
    ?assertEqual(Clock,maps:get(<<"clock">>,Removed))
end).


await_removed(_,0) -> error(stale_snapshot);
await_removed(Graph,N) ->
    _=sys:get_state(Graph),
    case ba_device_report:snapshot() of
        {error,no_authorized_membership} -> ok;
        _ -> receive after 10 -> await_removed(Graph,N-1) end
    end.
%% What ba_session_device_handler publishes; a report is named after it.
label() ->
    ok=swarm_published_state:open(swarm_label_instance),
    ok=swarm_published_state:publish(swarm_label_instance,<<"label">>).

with_graph(F) ->
    {ok,Graph}=swarm_local_graph:start_link(),
    try F(Graph) after gen_server:stop(Graph) end.
