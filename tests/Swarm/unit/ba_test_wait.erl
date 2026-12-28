%% For asynchronous effects without a completion message.
-module(ba_test_wait).
-export([until/1]).

until(Ready) -> poll(Ready,erlang:monotonic_time(millisecond)+2000).

poll(Ready,Deadline) ->
    case Ready() of
        true -> true;
        false ->
            case erlang:monotonic_time(millisecond)<Deadline of
                true -> timer:sleep(10),poll(Ready,Deadline);
                false -> false
            end
    end.
