%% One expiring sample per local collector. No roster or outstanding replies.
-module(swarm_problem_watch).
-export([read/3,receive_report/5,answer/2,valid_notice/1,valid_report/1]).
-ifdef(TEST).
-export([choose/3,adjust/2]).
-endif.
-define(LEASE,20000).
-define(ROWS,60).
-define(SCALE,1000000).

valid_notice(#{<<"problems_per_s">> := B,<<"quiet_ppm">> := Q,<<"closer_ppm">> := C,
               <<"expires_ms">> := End}=V)
        when map_size(V)=:=4,is_integer(B),B>=1,B=<50,is_integer(Q),is_integer(C),
             Q>=0,Q=<C,C=< ?SCALE,is_integer(End),End>0 -> ok.

valid_report(#{<<"health">> := Health,<<"seq">> := N,<<"expires_ms">> := End,
               <<"details">> := Fields}=V)
        when map_size(V)=:=4,is_integer(N),N>0,is_integer(End),End>0,
             is_map(Fields),map_size(Fields)=<8 ->
    true=(Health=:= <<"ok">> andalso map_size(Fields)=:=0) orelse Health=:= <<"closer">>,
    true=lists:all(fun({K,X}) -> is_binary(K) andalso byte_size(K)=<24 andalso
                                  is_integer(X) andalso X>=0 andalso X<1 bsl 53 end,maps:to_list(Fields)),ok.

%% The local Device may always decline. Sampling never prompts the user.
answer(Key,#{<<"expires_ms">> := Until}=Notice) ->
    Owner=self(),
    swarm_session_scope:spawn(fun() ->
        try
            true=swarm_device_config:allowed(inspect),
            {Health,Details}=(swarm_settings:component(session_reports)):problem(),
            case choose(Health,Notice,rand:uniform(?SCALE)) of
                true -> Owner ! {sampled,Key,Until,Health,Details};
                false -> ok
            end
        catch exit:_ -> ok; error:undef -> ok; error:{badmatch,false} -> ok end
    end).

choose(<<"ok">>,#{<<"quiet_ppm">> := Q},Draw) -> Draw=<min(Q,250000);
choose(<<"closer">>,#{<<"closer_ppm">> := C},Draw) -> Draw=<C.

read(Budget,Now,S) ->
    Sample=case S of
        #{sample := #{budget := Budget,until := End}=Old} when End>Now -> Old;
        _ -> #{id => swarm_hex:random(16),budget => Budget,until => undefined,
               quiet => 50000,closer => ?SCALE,rows => [],dropped => 0}
    end,
    #{id := Id,until := Last}=Sample,
    Next=case Last=:=undefined orelse Last-Now< ?LEASE div 2 of
        false -> Sample;
        true ->
            #{quiet := Q,closer := C}=Adjusted=adjust(Now,Sample),
            Notice=#{<<"problems_per_s">> => Budget,<<"quiet_ppm">> => Q,
                     <<"closer_ppm">> => C,<<"expires_ms">> => Now+?LEASE},
            EndAt=swarm_watch:renew(<<"watch_graph:",Id/binary>>,Notice,Last,Now,?LEASE),
            Adjusted#{until := EndAt,since => Now,received => 0,problems => 0}
    end,
    Rows=[R || #{received_ms := At}=R <- maps:get(rows,Next),Now-At< ?LEASE],
    View=(maps:with([budget,dropped],Next))#{sample => true,reports => Rows,
        quiet_ppm => maps:get(quiet,Next),closer_ppm => maps:get(closer,Next)},
    {View,S#{sample => Next#{rows := Rows}}}.

%% Adapt once per renewal, including replies discarded at the local limit.
adjust(_,#{until := undefined}=S) -> S;
adjust(Now,#{since := At,received := Count,budget := B,quiet := Q,closer := C}=S) ->
    Budget=B*(Now-At),
    Problems=maps:get(problems,S,0)*1000,
    Quiet=Count*1000-Problems,
    %% Leave half the budget free for trouble. Only thin problem reports
    %% when they alone exceed the budget, even with quiet replies silenced.
    Limit=min(Budget div 2,Budget-Problems),
    if Problems>Budget -> S#{quiet := 0,closer := max(1,C div 2)};
       Quiet>Limit -> S#{quiet := Q*Limit div Quiet};
       Problems*2<Budget,C< ?SCALE -> S#{closer := min(?SCALE,C*2)};
       Quiet*2<Limit,Q=:=0 -> S#{quiet := min(50000,C)};
       Quiet*2<Limit -> S#{quiet := min(min(250000,C),Q*2)};
       true -> S
    end.

receive_report(Author,Id,#{<<"expires_ms">> := Expiry}=Report,Now,
               #{sample := #{id := Id,until := End,budget := B,received := N}=Sample}=S)
        when Now<Expiry,Expiry=<End ->
    Seq=maps:get(<<"seq">>,Report),
    case lists:any(fun(#{device := P,<<"seq">> := Old}) -> P=:=Author andalso Old>=Seq end,
                   maps:get(rows,Sample)) of
        true -> S;
        false -> store(Author,Report,Now,S,Sample,B,N)
    end;
receive_report(_,_,_,_,S) -> S.

store(Author,Report,Now,S,Sample,B,N) ->
    Second=Now div 1000,
    Used=case Sample of #{second := Second,used := U} -> U;_ -> 0 end,
    Updated=case Used<B of
        true ->
            Row=(maps:remove(<<"expires_ms">>,Report))#{device => Author,received_ms => Now},
            Rows=[R || #{device := P}=R <- maps:get(rows,Sample),P=/=Author],
            Sample#{second => Second,used => Used+1,rows := [Row|lists:sublist(Rows,?ROWS-1)]};
        false -> Sample#{dropped := maps:get(dropped,Sample)+1}
    end,
    Problems=maps:get(problems,Sample,0)+case maps:get(<<"health">>,Report) of
        <<"closer">> -> 1;
        <<"ok">> -> 0
    end,
    S#{sample := Updated#{received := N+1,problems => Problems}}.
