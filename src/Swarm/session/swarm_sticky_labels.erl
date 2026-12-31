%% Public vocabulary only. Each protocol owns the lifetime of its observations.
-module(swarm_sticky_labels).
-export([values/0,attach/2]).
-export_type([label/0]).

-type label() :: recommended | needs_attention.

-spec values() -> #{label() => binary()}.
values() -> #{recommended => <<"Recommended">>,needs_attention => <<"Needs attention">>}.

-spec attach(label(),binary()) -> {label(),binary()}.
attach(Label,Peer) ->
    case is_map_key(Label,values()) of
        true -> {Label,Peer};
        false -> error(badarg)
    end.
