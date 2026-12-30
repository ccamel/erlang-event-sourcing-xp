-module(es_kernel_deadline).
-moduledoc "Absolute deadlines on the local monotonic clock, in milliseconds.".

-export([new/1, new/2, expired/1, remaining/1, response_timeout/1]).
-export_type([t/0]).

-type t() :: integer() | infinity.

-spec new(timeout()) -> t().
new(infinity) -> infinity;
new(Timeout) -> new(erlang:monotonic_time(millisecond), Timeout).

-spec new(integer(), timeout()) -> t().
new(StartedAt, infinity) when is_integer(StartedAt) -> infinity;
new(StartedAt, Timeout) when is_integer(StartedAt), is_integer(Timeout), Timeout >= 0 ->
    StartedAt + Timeout.

-spec expired(t()) -> boolean().
expired(infinity) -> false;
expired(Deadline) -> erlang:monotonic_time(millisecond) >= Deadline.

-spec remaining(t()) -> timeout().
remaining(infinity) -> infinity;
remaining(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

-spec response_timeout(t()) -> infinity | {abs, integer()}.
response_timeout(infinity) -> infinity;
response_timeout(Deadline) -> {abs, Deadline}.
