%% The four-party neighbour swap of docs/NEIGHBOUR-SWAPS.md: i trades its
%% neighbour o for candidate c, and c's neighbour d takes o, so all four keep
%% their number of links. Pure: the caller delivers messages, path events and
%% time, and performs the returned actions in order: use and leave start and
%% stop counting a peer as neighbour, without that being a failure. Not used by
%% a running Device yet.
%%
%% A View is what this Device knows now: neighbours, target, protected (links
%% that must stay), free (may take part), distance (fun: peer -> band|unknown).
-module(swarm_neighbour_swap).
-export([idle/0,start/6,message/5,path/3,expire/2]).

-define(HOLD_MS,20000).

idle() -> idle.

%% i: probe the candidate, if this Device can spare Old and would gain.
start(Id,Old,Candidate,#{neighbours := Ns,target := Target}=View,Now,idle) ->
    case may(View) andalso length(Ns)>=Target andalso can_leave(Old,View)
            andalso not lists:member(Candidate,Ns) andalso closer(Candidate,Old,View) of
        true -> {hold(Id,i,probing,Now,#{new => Candidate,old => Old}),[{connect,Candidate}]};
        false -> {idle,[]}
    end;
start(_,_,_,_,_,S) -> {S,[]}.

%% The path this Device asked for.
path(Peer,up,#{role := i,stage := probing,new := Peer,id := Id,old := Old}=S) ->
    {S#{stage := asked},[{send,Peer,{Id,{offer,Old}}}]};
path(Peer,up,#{role := d,stage := probing,new := Peer,id := Id,initiator := I}=S) ->
    {S#{stage := asked},[{send,Peer,{Id,{ask_old,I}}}]};
path(Peer,down,#{new := Peer,stage := Stage}=S) when Stage=/=committed -> refuse(S);
path(_,_,S) -> {S,[]}.

%% c
message(From,{Id,{offer,Old}},View,Now,idle) ->
    #{neighbours := Ns}=View,
    case may(View) andalso not lists:member(From,Ns) andalso farthest([From,Old],View) of
        D when D=/=false,D=/=none ->
            {hold(Id,c,asked,Now,#{new => From,old => D,back => From}),[{send,D,{Id,{ask,From,Old}}}]};
        _ -> {idle,[{send,From,{Id,no}}]}
    end;
%% d: it must get strictly closer by taking o instead of c.
message(From,{Id,{ask,I,O}},#{neighbours := Ns,self := Self}=View,Now,idle) ->
    case may(View) andalso Self=/=O andalso Self=/=I andalso can_leave(From,View)
            andalso not lists:member(O,Ns) andalso closer(O,From,View) of
        true -> {hold(Id,d,probing,Now,#{new => O,old => From,back => From,initiator => I}),[{connect,O}]};
        false -> {idle,[{send,From,{Id,no}}]}
    end;
%% o
message(From,{Id,{ask_old,I}},View,Now,idle) ->
    case may(View) andalso can_leave(I,View) of
        true -> {hold(Id,o,agreed,Now,#{new => From,old => I,back => From}),[{send,From,{Id,yes}}]};
        false -> {idle,[{send,From,{Id,no}}]}
    end;
message(From,{Id,{Ask,_}},_,_,S) when Ask=:=offer;Ask=:=ask_old -> {S,[{send,From,{Id,no}}]};
message(From,{Id,{ask,_,_}},_,_,S) -> {S,[{send,From,{Id,no}}]};
%% Yes travels o, d, c, i: everyone is reserved and nothing has changed.
message(From,{Id,yes},_,_,#{id := Id,role := c,stage := asked,back := Back,old := From}=S) ->
    {S#{stage := agreed},[{send,Back,{Id,yes}}]};
message(From,{Id,yes},_,_,#{id := Id,role := d,stage := asked,back := Back,new := From}=S) ->
    {S#{stage := agreed},[{send,Back,{Id,yes}}]};
message(From,{Id,yes},_,_,#{id := Id,role := i,stage := asked,new := From}=S) ->
    {S#{stage := committed},[{use,From},{send,From,{Id,commit}}]};
%% Commit travels i, c, d, o: new before old.
message(From,{Id,commit},_,_,#{id := Id,role := c,stage := agreed,back := From,old := D}=S) ->
    {S#{stage := committed},[{use,From},{send,D,{Id,commit}}]};
message(From,{Id,commit},_,_,#{id := Id,role := d,stage := agreed,back := From,new := O}=S) ->
    {S#{stage := committed},[{use,O},{send,O,{Id,commit}}]};
message(From,{Id,commit},_,_,#{id := Id,role := o,stage := agreed,back := From,old := I}) ->
    {idle,[{use,From},{send,From,{Id,done}},{leave,I},{send,I,{Id,release}},{close,I}]};
%% d lets c go only once o has taken it: until then it keeps both.
message(From,{Id,done},_,_,#{id := Id,role := d,stage := committed,new := From,old := C}) ->
    {idle,[{leave,C},{send,C,{Id,release}},{close,C}]};
message(From,{Id,release},_,_,#{id := Id,role := Role,stage := committed,old := From})
        when Role=:=i;Role=:=c -> {idle,[{leave,From},{close,From}]};
message(From,{Id,no},_,_,#{id := Id,stage := Stage}=S) when Stage=/=committed ->
    case From=:=maps:get(new,S) orelse From=:=maps:get(old,S) of
        true -> refuse(S);
        false -> {S,[]}
    end;
message(_,_,_,_,S) -> {S,[]}.

%% A reservation ends. Before commit the path made for the swap goes. After it
%% a Device that was not released keeps both links.
expire(Now,#{until := Until,stage := committed}) when Now>=Until -> {idle,[]};
expire(Now,#{until := Until,new := New}) when Now>=Until -> {idle,[{close,New}]};
expire(_,S) -> {S,[]}.

%% Tell whoever asked, and drop a path this Device made itself. c made none:
%% the path from i is i's to close.
refuse(#{id := Id,role := Role,new := New}=S) ->
    Tell=case S of #{back := Back} -> [{send,Back,{Id,no}}];_ -> [] end,
    Drop=case Role of i -> [{close,New}];d -> [{close,New}];_ -> [] end,
    {idle,Tell++Drop}.

hold(Id,Role,Stage,Now,Peers) -> Peers#{id => Id,role => Role,stage => Stage,until => Now+?HOLD_MS}.

may(#{free := Free}) -> Free.

can_leave(Peer,#{neighbours := Ns,protected := Protected}) ->
    lists:member(Peer,Ns) andalso not lists:member(Peer,Protected).

%% An unknown distance is never closer.
closer(A,B,#{distance := Distance}) ->
    case {Distance(A),Distance(B)} of
        {X,Y} when is_integer(X),is_integer(Y) -> X<Y;
        _ -> false
    end.

farthest(Not,#{neighbours := Ns,protected := Protected,distance := Distance}) ->
    Known=[{D,P} || P <- Ns--(Not++Protected),D <- [Distance(P)],is_integer(D)],
    case Known of
        [] -> none;
        _ -> element(2,lists:max(Known))
    end.
