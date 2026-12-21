%% Finding a feed for a stream through neighbours, for ba_audio_receiver: a
%% listener seeks the publication (`seek:`) a few hops out; a Device that has
%% it, or can reach it, answers with a feed and the path the audio takes
%% (`feed:`). Paths never include the asking Device. These functions work on
%% the receiver's state, as ba_neighbours works on the Session's.
-module(ba_feed_search).
-export([sought/4,fed/4,ensure_search/3,send_due_seeks/2,confirmed_for/3,prune_confirmed/2,
         path_usable/3,refresh_feed_paths/1,notify_seekers/3]).
-ifdef(TEST).
-export([source_path/2]).
-endif.
-define(SEARCH_FANOUT,4).
-define(MAX_SEARCH_DEPTH,4).
-define(MAX_SEEN_SEARCHES,256).

neighbours() ->
    try ba_session:current() of {ok,#{neighbours := Ns}} -> Ns;_ -> [] catch exit:_ -> [] end.
fresh() -> binary:encode_hex(crypto:strong_rand_bytes(16)).
now_ms() -> erlang:monotonic_time(millisecond).

sought(Peer,Wire,#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"search">> := Search,<<"depth">> := Depth},S) ->
    {Key,_}=ba_stream_routing:unwire(Wire),
    Pub={Origin,Key,Inc},
    HasContract=maps:is_key({publish,Peer,Key},maps:get(contracts,S,#{})),
    HasCap=map_size(maps:get(providers,S,#{}))<16,
    case {ba_audio_receiver:provider_source(Key,Inc,S),HasContract,HasCap} of
        {{ok,_},true,true} ->
            notify_seekers(Pub,Key,add_seeker(Pub,Peer,Search,S));
        {_,true,true} ->
            _=ba_stream_routing:send(Peer,<<"feed:",(ba_stream_routing:wire(Key,Inc))/binary>>,fun() -> ba_stream_format:feed(Origin,Inc,Search,capacity,[]) end),
            S1=add_seeker(Pub,Peer,Search,S),
            forward_seek(Peer,Pub,Key,Search,Depth,S1);
        _ ->
            forward_seek(Peer,Pub,Key,Search,Depth,S)
    end.

forward_seek(From,Pub,_Key,Search,Depth,S) when Depth<?MAX_SEARCH_DEPTH ->
    Seen=maps:get(seen_searches,S,#{}),
    case maps:is_key(Search,Seen) of
        true -> S;
        false ->
            S1=remember_search(Search,S),
            Peers=neighbours(),
            Targets=search_targets(From,Pub,Peers),
            case Targets of
                [] -> S1;
                _ ->
                    Searches=maps:get(searches,S1,#{}),
                    case maps:is_key(Pub,Searches) of
                        true -> S1;
                        false -> ba_audio_receiver:queue(put_search(Pub,Search,Depth+1,Targets,S1))
                    end
            end
    end;
forward_seek(_,_,_,_,_,S) -> S.

fed(Peer,Wire,#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"status">> := Status}=V,S) ->
    {Key,_}=ba_stream_routing:unwire(Wire),
    Pub={Origin,Key,Inc},
    Path=maps:get(<<"path">>,V,case Peer=:=Origin of true -> [Origin];false -> [] end),
    Paths=maps:get(peer_paths,S,#{}),
    Known=maps:get(Pub,Paths,#{}),
    Confirmed=maps:get(confirmed_feeds,S,#{}),List=maps:get(Pub,Confirmed,[]),
    Usable=ba_stream_format:feed_status(Status)=:=confirmed andalso valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)),
    Peers=case Usable of true -> List++[Peer || not lists:member(Peer,List)];false -> lists:delete(Peer,List) end,
    Updated=case Peers of [] -> maps:remove(Pub,Confirmed);_ -> Confirmed#{Pub => Peers} end,
    S#{peer_paths => Paths#{Pub => Known#{Peer => Path}},confirmed_feeds => Updated}.

%% Path vectors are bounded signalling metadata. A held backup must already
%% have a source path which does not include this receiver.
valid_path(Origin,Peer,[Origin|_]=Path,Self) ->
    length(Path)=<8 andalso lists:last(Path)=:=Peer andalso
        length(Path)=:=length(lists:usort(Path)) andalso not lists:member(Self,Path);
valid_path(_,_,_,_) -> false.
path_usable({Origin,_,_}=Pub,Peer,S) ->
    Known=maps:get(Pub,maps:get(peer_paths,S,#{}),#{}),
    Path=maps:get(Peer,Known,case Peer=:=Origin of true -> [Origin];false -> [] end),
    valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)).

source_path({Origin,Key,Inc}=Pub,S) ->
    Self=maps:get(self_id,S,Origin),
    case maps:get(Key,maps:get(sources,S,#{}),undefined) of
        #{offer := #{incarnation := Inc}} when Self=:=Origin -> [Origin];
        _ ->
            Paths=maps:get(Pub,maps:get(peer_paths,S,#{}),#{}),
            %% Advertise the selected route immediately on promotion. A
            %% delayed native source event must not restore the old path.
            Primary=fun(Ssrc) ->
                case maps:get({stream,Ssrc},maps:get(feeds,S,#{}),undefined) of
                    #{mode := standby,primary := Selected} -> Selected;
                    _ -> maps:get(Ssrc,maps:get(active_inputs,S,#{}),undefined)
                end
            end,
            Fresh=[P || #{media := P,fresh := true,state := active,incarnation := I,
                intent := #{device := O,source_key := K}} <- maps:values(maps:get(subscriptions,S,#{}))++
                    maps:values(maps:get(audio_paths,S,#{})),I=:=Inc,O=:=Origin,K=:=Key],
            Candidates=[Path++[Self] || {Worker,{Ssrc,Conn,{Peer,K,_},_}} <- maps:to_list(maps:get(route_inputs,S,#{})),
                K=:=ba_stream_routing:wire(Key,Inc),lists:member(Worker,Fresh),Primary(Ssrc)=:=Conn,
                Path <- [maps:get(Peer,Paths,[])],valid_path(Origin,Peer,Path,Self),length(Path)<8],
            case Candidates of [First|_] -> First;[] -> [] end
    end.

refresh_feed_paths(#{self_id := Self,subscriptions := Subs,sources := Sources}=S) ->
    Pubs=lists:usort([{O,K,I} || #{intent := #{device := O,source_key := K},incarnation := I} <- maps:values(Subs)]++
                    [{Self,K,I} || {K,#{offer := #{incarnation := I}}} <- maps:to_list(Sources)]),
    Current=maps:from_list([{Pub,source_path(Pub,S)} || Pub <- Pubs]),
    Old=maps:get(local_paths,S,#{}),
    Changed=[{Pub,Path} || {Pub,Path} <- maps:to_list(Current),maps:get(Pub,Old,[]) =/= Path],
    lists:foldl(fun({{Origin,Key,Inc}=Pub,Path},Acc) ->
        [send_feed(Peer,Pub,fresh(),Path) || {{Peer,K},#{listen := #{<<"incarnation">> := I}}} <-
            maps:to_list(maps:get(providers,Acc,#{})),K=:=ba_stream_routing:wire(Key,Inc),I=:=Inc],
        notify_seekers({Origin,Key,Inc},Key,Acc)
    end,S#{local_paths => Current},Changed);
refresh_feed_paths(S) -> S.

send_feed(Peer,{Origin,Key,Inc},Search,Path) ->
    Status=case Path=/=[] andalso not lists:member(Peer,Path) of true -> confirmed;false -> capacity end,
    ba_stream_routing:send(Peer,<<"feed:",(ba_stream_routing:wire(Key,Inc))/binary>>,
        fun() -> ba_stream_format:feed(Origin,Inc,Search,Status,Path) end).

ensure_search({Origin,_,_}=Pub,Neighbours,S) ->
    Peers=case lists:member(Origin,Neighbours) of
        true -> [Origin|lists:delete(Origin,Neighbours)];
        false -> Neighbours
    end,
    Searches=maps:get(searches,S,#{}),Now=now_ms(),
    case maps:get(Pub,Searches,undefined) of
        #{depth := 0,pending := Pending,next := NextAt}=R ->
            %% Keep the pacing deadline when peers arrive or confirm a feed.
            Unsent=[P || P <- Pending,lists:member(P,Peers)]++((Peers--Pending)--maps:get(sent,R)),
            case {Unsent,Peers,maps:get(retry,R,Now)} of
                {[],[_|_],At} when is_integer(NextAt),At=<Now ->
                    Search=fresh(),
                    Next=put_search(Pub,Search,0,Peers,S),
                    remember_search(Search,Next);
                {[],[],_} ->
                    S#{searches => Searches#{Pub := maps:remove(retry,R#{pending := []})}};
                _ -> S#{searches => Searches#{Pub := R#{pending := Unsent}}}
            end;
        _ when Peers=:=[] -> S;
        _ ->
            Search=fresh(),
            put_search(Pub,Search,0,Peers,remember_search(Search,S))
    end.

put_search(Pub,Search,Depth,Peers,S) ->
    Searches=maps:get(searches,S,#{}),
    Next=maps:get(next,maps:get(Pub,Searches,#{}),now_ms()),
    S#{searches => Searches#{Pub => #{id => Search,depth => Depth,pending => Peers,sent => [],next => Next}}}.

send_due_seeks(#{searches := Searches,subscriptions := Subs}=S,Now) ->
    Peers=neighbours(),
    Live=maps:from_keys([{Origin,Key,Inc} ||
        #{intent := #{device := Origin,source_key := Key},incarnation := Inc} <- maps:values(Subs)],true),
    Active=maps:filter(fun(Pub,#{depth := Depth}) -> Depth>0 orelse maps:is_key(Pub,Live) end,Searches),
    S#{searches := maps:map(fun({Origin,Key,Inc},R) ->
        case R of
            #{id := Search,depth := Depth,pending := Pending,sent := Sent,next := At} when is_integer(At),At=<Now ->
                case [P || P <- Pending,lists:member(P,Peers)] of
                    [Peer|Rest] ->
                        Ref=make_ref(),
                        ba_gossip:direct(Peer,<<"seek:",(ba_stream_routing:wire(Key,Inc))/binary>>,ba_stream_format:seek(Origin,Inc,Search,Depth),
                            {{Origin,Key,Inc},Ref}),
                        %% Pace from processing, so a busy gossip mailbox cannot release a burst.
                        maps:remove(retry,R#{pending := Rest,sent := [Peer|Sent],next := {awaiting,Ref}});
                    [] -> R#{pending := []}
                end;
            _ -> R
        end
    end,Active)};
send_due_seeks(S,_) -> S.

search_targets(Exclude,{Origin,_,_},Peers) ->
    lists:sublist([P || P <- Peers,P=/=Exclude,P=/=Origin],?SEARCH_FANOUT).

confirmed_for({Origin,_,_}=Pub,Peers,S) ->
    List=[P || P <- maps:get(Pub,maps:get(confirmed_feeds,S,#{}),[]),lists:member(P,Peers),path_usable(Pub,P,S)],
    case lists:member(Origin,List) of true -> [Origin|lists:delete(Origin,List)];false -> List end.

prune_confirmed(Peers,S) ->
    Confirmed=maps:get(confirmed_feeds,S,#{}),
    S#{confirmed_feeds => maps:map(fun(_,List) -> [P || P <- List,lists:member(P,Peers)] end,Confirmed)}.

add_seeker(Pub,Peer,Search,S) ->
    Seekers=maps:get(pending_seekers,S,#{}),
    Current=maps:get(Pub,Seekers,#{}),
    case map_size(Current)<32 orelse is_map_key(Peer,Current) of
        true -> S#{pending_seekers => Seekers#{Pub => Current#{Peer => Search}}};
        false -> S
    end.

notify_seekers(Pub,_Key,S) ->
    Seekers=maps:get(pending_seekers,S,#{}),
    Waiting=maps:get(Pub,Seekers,#{}),Path=source_path(Pub,S),
    Remaining=maps:filter(fun(Peer,Search) ->
        case Path=/=[] andalso not lists:member(Peer,Path) of
            true -> send_feed(Peer,Pub,Search,Path),false;
            false -> true
        end
    end,Waiting),
    case map_size(Remaining) of
        0 -> S#{pending_seekers => maps:remove(Pub,Seekers)};
        _ -> S#{pending_seekers => Seekers#{Pub => Remaining}}
    end.

remember_search(Search,S) ->
    Seen=maps:get(seen_searches,S,#{}),
    Trimmed=case map_size(Seen)>=?MAX_SEEN_SEARCHES of
        true -> maps:from_list(lists:sublist(maps:to_list(Seen),?MAX_SEEN_SEARCHES div 2));
        false -> Seen
    end,
    S#{seen_searches => Trimmed#{Search => true}}.
