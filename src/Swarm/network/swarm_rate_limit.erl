%% Per sender token buckets. One token is 1000 units so a millisecond
%% replenishes Rate units. A drop needs no state update or wakeup timer.
-module(swarm_rate_limit).
-export([take/3]).

take(datagram,Bucket,Now) -> take(800,400,Bucket,Now);
take(request,Bucket,Now) -> take(16,32,Bucket,Now).

take(_,Burst,undefined,Now) -> {ok,{Now,1000*(Burst-1)}};
take(Rate,Burst,{At,Left},Now) ->
    Available=min(Burst*1000,Left+(Now-At)*Rate),
    case Available>=1000 of
        true -> {ok,{Now,Available-1000}};
        false -> drop
    end.
