%%%-------------------------------------------------------------------
%% @doc es_xp public API
%% @end
%%%-------------------------------------------------------------------

-module(es_xp_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    maybe
        {ok, Instance} ?= es_kernel_instance:current(),
        start(es_kernel_instance:store(Instance))
    end.

stop(_State) ->
    ok.

start(Store) ->
    Stores = lists:usort(maps:values(Store)),
    {ok, _} = application:ensure_all_started(Stores),
    ok = es_kernel_registry:register(
        bank_account, #{domain => #{runtime => erlang, module => bank_account_aggregate}}
    ),
    case application:get_env(es_xp, qjs_module) of
        {ok, QjsModule} ->
            {ok, _} = application:ensure_all_started(es_runtime_wasm),
            PrivDir = code:priv_dir(es_xp),
            ok = es_kernel_registry:register(
                promotion_campaign,
                #{
                    domain => #{
                        runtime => es_runtime_wasm_qjs,
                        module => QjsModule,
                        source => filename:join(PrivDir, "promotion_campaign.js"),
                        snapshot_version => 1,
                        timeout => 5000,
                        limits => #{
                            fuel => infinity,
                            max_memory_pages => 4096,
                            max_heap_words => 16 * 1024 * 1024
                        }
                    }
                }
            );
        undefined ->
            ok
    end,

    es_xp_sup:start_link(Store).
