%% Which neighbours get an author's river records as fingerprints only. A pure
%% value; its owner (swarm_gossip) keeps it. Everyone starts eager, so a new
%% author's first record floods; a neighbour that sends a duplicate is pruned
%% (made lazy for that author) and grafted back when it is needed again.
%% What remains eager per author is the first-arrival tree.
-module(swarm_gossip_tree).
-export([new/0,lazy/2,prune/3,graft/3,drop/2]).
%% At capacity forget one author, preserving the other learned paths.
%% Any entry can be forgotten safely: its next record goes out in full.
-define(MAX_AUTHORS,256).

new() -> #{}.
lazy(Author,Tree) -> maps:get(Author,Tree,[]).

prune(Author,Peer,Tree) when map_size(Tree)>=?MAX_AUTHORS,not is_map_key(Author,Tree) ->
    {Victim,_,_}=maps:next(maps:iterator(Tree)),
    prune(Author,Peer,maps:remove(Victim,Tree));
prune(Author,Peer,Tree) -> Tree#{Author => ordsets:add_element(Peer,lazy(Author,Tree))}.

graft(Author,Peer,Tree) -> put_lazy(Author,ordsets:del_element(Peer,lazy(Author,Tree)),Tree).

%% A neighbour that left is lazy for nobody.
drop(Peer,Tree) -> maps:fold(fun(Author,Peers,Acc) -> put_lazy(Author,ordsets:del_element(Peer,Peers),Acc) end,Tree,Tree).

put_lazy(Author,[],Tree) -> maps:remove(Author,Tree);
put_lazy(Author,Peers,Tree) -> Tree#{Author => Peers}.
